defmodule KilnCMS.Security.UpgradeReport do
  @moduledoc """
  What the updater says it did, or refused to do (ADR 0121): one append-only
  row per report, written by the updater's credential
  (`KilnCMS.Security.Updater`) and read by platform admins.

  A report is **for display**. Nothing reads one to decide anything, with one
  exception: a terminal report closes the open
  `KilnCMS.Security.UpgradeRequest` it names, in the report's own
  transaction, so a five-minute upgrade does not hold the slot for two hours.
  A pending request is closed by any credential's terminal report (a refusal
  comes before a claim). A claimed one is closed only by the credential that
  claimed it. A report naming a request that is expired, cancelled, closed
  or missing, or claimed by another credential, **is still stored** and
  closes nothing: a large database can outlast the request's time, and the
  page must not say "expired" on a site that upgraded.

  So a forged report (a stolen credential, or an admin who minted one)
  changes a page and can swallow one press of the button, and nothing else.

  ## What it holds

    * `outcome`: `upgraded`, `refused`, `failed` or `rolled_back`, all
      terminal, or `unknown` (below).
    * `reason`: one of `reasons/0`, or nil.
    * `from_version`, `to_version`: final `X.Y.Z` versions
      (`KilnCMS.Security.Validations.FinalVersion`). Both are required
      unless the outcome is `refused` or `unknown`: the updater refuses a
      site whose running image is not a signed release without knowing
      either.
    * `trigger`: `button` (a request) or `automatic` (a security patch the
      updater applied on its own evidence), or `unknown` (below).
    * `request_id`: the request it answers, if any. A plain id with no
      foreign key: the row it names may be gone.
    * `credential_id`: the reporting credential, from the actor and never
      from input.
    * `reported_at`: when the app received it.

  No free text and no log lines: container output can hold secrets, so it
  stays in the updater's log on the host.

  ## A value from a newer updater

  The updater and the app are different versions by design, and a report is
  never refused for that. So `:report` takes `outcome`, `reason` and
  `trigger` as text: lowercase letters, digits and underscores, 64 at most.
  A name this release knows is stored as itself. `KilnCMS.Types.KnownAtom`
  refuses to write a name it does not know, so one this release does not
  know is stored as `unknown` (an outcome, which is not terminal and closes
  nothing, or a trigger) or `other` (a reason), and its text is not kept.
  Anything outside that shape is refused, and so is a report with no
  outcome or no trigger.

  The three columns are `KnownAtom` for the other direction: a row a newer
  release of the app wrote loads here as `KilnCMS.Types.UnknownAtom`
  instead of failing the read.

  Instance-wide (no `multitenancy` block), with no reference to a user. Not
  an API surface: absent from JSON:API, GraphQL and MCP.
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Security.UpgradeReport.Changes

  # Each ends the upgrade it reports on.
  @terminal [:upgraded, :refused, :failed, :rolled_back]

  # `:unknown` stands in for an outcome this release has no name for.
  @outcomes @terminal ++ [:unknown]

  @reasons [
    # The image is not signed by the trusted repository's release workflow.
    :not_signed,
    # The release was withdrawn by a signed statement.
    :withdrawn,
    # The version is lower than the running one, a pre-release, more than one
    # minor ahead, or across a major.
    :downgrade,
    :prerelease,
    :skipped_minor,
    :major_upgrade,
    # The release needs something of the operator that was not acknowledged.
    :operator_action_required,
    # The new image failed, and returning to the old one is not known safe.
    :no_rollback_path,
    # A check before the swap failed (disk, backup directory, a running
    # backup), the new image did not boot, or it did not become healthy.
    :preflight_failed,
    :boot_failed,
    :health_check_failed,
    # The request was no longer open, or another upgrade took its place.
    :superseded,
    # What the policy command adds (`Kiln.Release.UpgradePolicy.reasons/0`,
    # which must stay a subset of this list). The running image is not a
    # signed release; a digest carries two manifests; a manifest is
    # malformed, or names another version than its certificate or the tag.
    :running_not_signed,
    :multiple_manifests,
    :invalid_manifest,
    :manifest_mismatch,
    # The release needs a newer policy than the running image carries; the
    # site already runs it; the request names another version.
    :policy_too_old,
    :already_running,
    :target_mismatch,
    # Why a release was not applied automatically.
    :auto_patches_off,
    :not_a_patch,
    :not_auto_applicable,
    :clock_before_release,
    :delay_not_elapsed,
    :outside_maintenance_window,
    # Anything else, and any reason this release has no name for.
    :other
  ]

  # `:unknown` stands in for a trigger this release has no name for.
  @triggers [:button, :automatic, :unknown]

  # What `outcome`, `reason` and `trigger` must look like before they are
  # looked up.
  @slug ~r/\A[a-z0-9_]{1,64}\z/

  postgres do
    table "upgrade_reports"
    repo KilnCMS.Repo

    custom_indexes do
      index [:reported_at]
      index [:request_id]
    end
  end

  actions do
    defaults [:read]

    # The System page's list: newest first.
    read :list do
      prepare build(sort: [reported_at: :desc, id: :desc])
      pagination keyset?: true, offset?: false, required?: false, default_limit: 20
    end

    create :report do
      accept [:from_version, :to_version, :request_id]

      argument :outcome, :string do
        allow_nil? false
        constraints match: @slug
      end

      argument :reason, :string do
        constraints match: @slug
      end

      argument :trigger, :string do
        allow_nil? false
        constraints match: @slug
      end

      change Changes.NameOutcome

      validate {KilnCMS.Security.Validations.FinalVersion, attribute: :from_version}
      validate {KilnCMS.Security.Validations.FinalVersion, attribute: :to_version}

      validate present([:from_version, :to_version]),
        where: [attribute_in(:outcome, [:upgraded, :failed, :rolled_back])],
        message: "is required for this outcome"

      change Changes.Receive
    end
  end

  policies do
    # Instance-wide, tenant-less: the global-role check, NOT `OrgAdmin`.
    # No API key reads a report, whatever its access and whoever owns it.
    policy action_type(:read) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Writing a report is the updater's alone. No person, a platform admin
    # included, writes one, and there is no update or destroy.
    policy action(:report) do
      authorize_if KilnCMS.Security.Checks.Updater
    end
  end

  attributes do
    uuid_primary_key :id

    # `KnownAtom`: see "A value from a newer updater".
    attribute :outcome, KilnCMS.Types.KnownAtom do
      allow_nil? false
      constraints one_of: @outcomes
      public? true
    end

    attribute :reason, KilnCMS.Types.KnownAtom do
      constraints one_of: @reasons
      public? true
    end

    attribute :from_version, :string do
      constraints max_length: 32
      public? true
    end

    attribute :to_version, :string do
      constraints max_length: 32
      public? true
    end

    attribute :trigger, KilnCMS.Types.KnownAtom do
      allow_nil? false
      constraints one_of: @triggers
      public? true
    end

    # No foreign key: a report outlives the request it names.
    attribute :request_id, :uuid, public?: true

    # The reporting credential. A plain id, from the actor.
    attribute :credential_id, :uuid do
      allow_nil? false
      public? true
    end

    create_timestamp :reported_at, public?: true, type: :utc_datetime_usec
  end

  @doc "Every outcome a report can store."
  @spec outcomes() :: [atom()]
  def outcomes, do: @outcomes

  @doc "The outcomes that end the upgrade they report on."
  @spec terminal_outcomes() :: [atom()]
  def terminal_outcomes, do: @terminal

  @doc "Every reason a report can store."
  @spec reasons() :: [atom()]
  def reasons, do: @reasons

  @doc "Every trigger."
  @spec triggers() :: [atom()]
  def triggers, do: @triggers

  @doc """
  Whether `outcome` ends the upgrade it reports on, and so may close a
  request. Never `:unknown`, nor a value this release doesn't know
  (`KilnCMS.Types.UnknownAtom`).
  """
  @spec terminal?(term()) :: boolean()
  def terminal?(outcome), do: outcome in @terminal
end
