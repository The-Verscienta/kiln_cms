defmodule KilnCMS.Security.UpgradeRequest do
  @moduledoc """
  A platform admin's wish that the installation be upgraded to a version
  (ADR 0121). The app only asks: the updater, a program outside it, reads the
  open request, claims it, verifies the signed release and swaps the image.

  A request names a version and nothing else. It has no image reference,
  digest or URL, and the version is a final `X.Y.Z`
  (`KilnCMS.Security.Validations.FinalVersion`), because the updater puts it
  in an image reference.

  ## The lifecycle

      pending ──claim──▶ claimed ──close──▶ closed
         │  │               │
         │  └──close────────┼──────────────▶ closed
         ├─cancel─▶ cancelled
         └─expire─▶ expired ◀──expire───────┘

    * `:pending`: asked for (`:request`), and waiting for the updater. It
      expires after an hour (`pending_ttl_s/0`).
    * `:claimed`: the updater took it (`:claim`), under the random
      `claim_id` it sent and the credential it presented. It expires a fixed
      two hours after the claim. The same claim id from the same credential
      again is answered with the same row, unchanged, so a lost response
      does not strand the updater. Another claim id, or another credential,
      is refused.
    * `:cancelled`: a platform admin withdrew it (`:cancel`), which only a
      pending request allows.
    * `:expired`: its time ran out (`:expire`).
    * `:closed`: the updater's terminal report ended it (`:close`, run by
      `KilnCMS.Security.UpgradeReport`'s `:report` and by nothing else). A
      claimed request is closed only by the credential that claimed it.

  ## One open at a time

  A request is **open** while it is pending or claimed and its `expires_at`
  is still ahead of the database's clock. `:request` locks the row holding
  the slot, marks it `:expired` when its time ran out, and refuses otherwise
  (`KilnCMS.Security.Errors.UpgradeRequestRefused`, `:already_open`). A
  partial unique index (`:one_open`) backs that up for two requests that
  start in the same instant: the second gets the same error, not an
  exception.

  ## No read writes

  The expiry is a stored time. `:open` compares it with the database's
  `now()` and writes nothing, so a timed-out row simply stops being
  returned. `:claim`, `:cancel`, `:close` and `:expire` lock the row
  (`get_and_lock_for_update()`) and judge its state and time as locked: they
  read the database's clock after the lock is held
  (`KilnCMS.Security.UpgradeRequest.Clock`), so a write that waited for
  another judges the row as that one left it, at the time it got the lock.
  `KilnCMS.Security.UpgradeRequestSweepWorker` marks timed-out rows
  `:expired`, which only tidies and records the event.

  A state this release doesn't know (`KilnCMS.Types.UnknownAtom`) is open in
  no sense: no read returns it as open and no transition moves it.

  ## Instance-wide, and no person on the row

  No `multitenancy` block, and the person gate is the global role
  (`KilnCMS.Accounts.Checks.PlatformAdmin`), never `OrgAdmin`. Who asked is
  in the instance security log (`upgrade_requested`) and not on the row, so
  the table has no reference to a user, as `KilnCMS.Backups.Run` has none.
  `claimed_by_credential_id` is a plain id, set from the actor and never
  from input.

  ## Who may do what

    * a platform admin reads requests, asks for one and cancels a pending
      one. Under a shared console origin
      (`KilnCMS.Accounts.ConsoleOrigin`) asking is refused and cancelling is
      not: cancelling only takes a wish away;
    * the updater (`KilnCMS.Security.Updater`) reads the open request and
      claims it;
    * the `:upgrades` system actor (`KilnCMS.Security.upgrades_system/0`)
      expires and closes, and makes the two reads those need;
    * everyone else, a site's admin included, nothing.

  Every change is recorded in the instance security log, in the change's own
  transaction. No read is.

  Not an API surface: absent from JSON:API, GraphQL and MCP.

  ## Configuration

  Two application keys, set in `config/config.exs`. Neither has an
  environment variable yet:

    * `config :kiln_cms, :upgrade_request_pending_ttl_s`: how long a pending
      request stays open, in seconds. `3600` by default; a value below 60 is
      read as 60 and one above 86 400 (24 hours) as 86 400
      (`pending_ttl_s/0`).
    * `config :kiln_cms, :upgrade_request_sweep_cron`: when
      `KilnCMS.Security.UpgradeRequestSweepWorker` runs, a cron expression.
      Every five minutes by default; `false` turns it off.
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.UpgradeRequest.Changes

  @states [:pending, :claimed, :cancelled, :expired, :closed]

  # The states that hold the one slot, while their time has not run out.
  @open [:pending, :claimed]

  # A claimed request expires this long after its claim. Fixed: it is the
  # updater's budget for one upgrade, not an operator's setting.
  @claimed_ttl_s 2 * 3600

  @default_pending_ttl_s 3600

  # The bounds of the pending time. Under a minute the updater's poll could
  # miss a request; over a day a forgotten press would still upgrade the site.
  @min_pending_ttl_s 60
  @max_pending_ttl_s 24 * 3600

  # A uuid, or a token of the same alphabet: what the updater makes up for
  # one claim.
  @claim_id ~r/\A[A-Za-z0-9_-]{16,64}\z/

  postgres do
    table "upgrade_requests"
    repo KilnCMS.Repo

    # SQL for the partial `:one_open` identity: one row holds the slot.
    identity_wheres_to_sql one_open: "state IN ('pending', 'claimed')"

    custom_indexes do
      index [:inserted_at]
    end
  end

  actions do
    defaults [:read]

    # The System page's history: newest first.
    read :list do
      prepare build(sort: [inserted_at: :desc, id: :desc])
      pagination keyset?: true, offset?: false, required?: false, default_limit: 20
    end

    # The open request, if there is one: what the updater polls and the page
    # shows. Judged on the database's clock, and writes nothing.
    read :open do
      get? true
      filter expr(state in ^@open and expires_at > fragment("(now() AT TIME ZONE 'UTC')"))
    end

    # The row holding the slot, locked, its time run out or not: `:request`'s
    # look before it inserts.
    read :slot_for_update do
      filter expr(state in ^@open)
      prepare build(lock: :for_update)
    end

    # One request by id, locked: a terminal report's look at the request it
    # names (`KilnCMS.Security.UpgradeReport`).
    read :for_update do
      get_by :id
      prepare build(lock: :for_update)
    end

    # The rows holding the slot past their time: the sweep's.
    read :timed_out do
      filter expr(state in ^@open and expires_at <= fragment("(now() AT TIME ZONE 'UTC')"))
    end

    create :request do
      accept [:target_version]

      validate {KilnCMS.Security.Validations.FinalVersion, attribute: :target_version}

      change Changes.TakeSlot

      change {Record,
              type: :upgrade_requested,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # The updater takes the request. Judged on the locked row.
    update :claim do
      accept []
      require_atomic? false

      argument :claim_id, :string do
        allow_nil? false
        constraints match: @claim_id, max_length: 64
      end

      change get_and_lock_for_update()
      change Changes.Claim

      change {Record,
              type: :upgrade_request_claimed,
              scope: :instance,
              mode: :in_transaction,
              when: &__MODULE__.moved?/2,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # A platform admin withdraws a pending request.
    update :cancel do
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      change {Changes.End, to: :cancelled}

      change {Record,
              type: :upgrade_request_cancelled,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # The slot's time ran out: the sweep's, and `:request`'s before it
    # inserts.
    update :expire do
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      change {Changes.End, to: :expired}

      change {Record,
              type: :upgrade_request_expired,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # The credential that claimed it was revoked: the claim is given up, so
    # the slot is free at once instead of when the claim's two hours run
    # out. `UpdaterCredential`'s `:revoke` runs this in its own transaction,
    # and nothing else does. `credential_id` is the revoked credential, which
    # must be the one holding the claim.
    update :release do
      accept []
      require_atomic? false

      argument :credential_id, :uuid, allow_nil?: false

      change get_and_lock_for_update()
      change {Changes.End, to: :expired, release?: true}

      change {Record,
              type: :upgrade_request_expired,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # A terminal report ends the request: `UpgradeReport`'s `:report` runs
    # this in its own transaction, and nothing else does. `credential_id` is
    # the reporting credential, which must be the one that claimed a claimed
    # request. `outcome` is for the event only.
    update :close do
      accept []
      require_atomic? false

      argument :credential_id, :uuid, allow_nil?: false

      argument :outcome, :string do
        allow_nil? false
        constraints max_length: 64
      end

      change get_and_lock_for_update()
      change {Changes.End, to: :closed}

      change {Record,
              type: :upgrade_request_closed,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end
  end

  policies do
    # Instance-wide, tenant-less: the global-role check, NOT `OrgAdmin`.
    # No API key, whatever its access and whoever owns it: these are a
    # signed-in person's, in the console.
    policy action([:read, :list]) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # The open request: the page's read, and the updater's poll. The updater
    # is not an account and carries no key, so the forbid never meets it.
    policy action(:open) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if KilnCMS.Security.Checks.Updater
    end

    # Asking and withdrawing are a platform admin's, so a person is on every
    # `upgrade_requested` and `upgrade_request_cancelled` event. A platform
    # admin's API key is refused, a `:read_write` one included.
    policy action([:request, :cancel]) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Claiming is the updater's alone.
    policy action(:claim) do
      authorize_if KilnCMS.Security.Checks.Updater
    end

    # Expiring, releasing, closing and the locked reads behind them: closed to every
    # person and to the updater.
    policy action([:slot_for_update, :for_update, :timed_out, :expire, :release, :close]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :upgrades}
    end

    # Any action not named above matches no policy and is forbidden.
  end

  attributes do
    uuid_primary_key :id

    # A final `X.Y.Z`: see the moduledoc.
    attribute :target_version, :string do
      allow_nil? false
      constraints max_length: 32
      public? true
    end

    # A `KnownAtom` from the first release: the list may grow, and an unknown
    # state is open in no sense.
    attribute :state, KilnCMS.Types.KnownAtom do
      allow_nil? false
      default :pending
      constraints one_of: @states
      public? true
    end

    # Constant column backing the partial "one open request" identity.
    attribute :open_slot, :integer do
      allow_nil? false
      default 0
      writable? false
      public? false
    end

    # When the request stops being open unless something moves it first: an
    # hour after it was asked for, then two hours after its claim.
    attribute :expires_at, :utc_datetime_usec do
      allow_nil? false
      public? true
    end

    attribute :claimed_at, :utc_datetime_usec, public?: true

    # When a terminal report closed it. Nil on a cancelled or expired one.
    attribute :closed_at, :utc_datetime_usec, public?: true

    # The random id the updater sent with its claim.
    attribute :claim_id, :string do
      constraints match: @claim_id, max_length: 64
      public? true
    end

    # The credential that claimed it. A plain id, from the actor.
    attribute :claimed_by_credential_id, :uuid, public?: true

    timestamps()
  end

  identities do
    identity :one_open, [:open_slot] do
      where expr(state in [:pending, :claimed])
      message "an upgrade request is already open"
    end
  end

  @doc """
  Whether `claim_id` is one `:claim` takes: 16 to 64 letters, digits,
  underscores and hyphens, which a uuid is.
  """
  @spec claim_id?(term()) :: boolean()
  def claim_id?(claim_id), do: is_binary(claim_id) and Regex.match?(@claim_id, claim_id)

  @doc "Every state."
  @spec states() :: [atom()]
  def states, do: @states

  @doc "The states that hold the slot."
  @spec open_states() :: [atom()]
  def open_states, do: @open

  @doc """
  How long a pending request stays open, in seconds:
  `config :kiln_cms, :upgrade_request_pending_ttl_s`, an hour by default.
  Held between a minute and 24 hours: a lower value is read as a minute and
  a higher one as 24 hours. Anything that is not an integer is read as the
  default. Read when a request is made.
  """
  @spec pending_ttl_s() :: pos_integer()
  def pending_ttl_s do
    case Application.get_env(:kiln_cms, :upgrade_request_pending_ttl_s, @default_pending_ttl_s) do
      seconds when is_integer(seconds) ->
        seconds |> max(@min_pending_ttl_s) |> min(@max_pending_ttl_s)

      _other ->
        @default_pending_ttl_s
    end
  end

  @doc "How long a claimed request stays open after its claim, in seconds."
  @spec claimed_ttl_s() :: pos_integer()
  def claimed_ttl_s, do: @claimed_ttl_s

  @doc """
  Whether `request` is open at `now` (the database's clock): pending or
  claimed, with its time not yet run out.
  """
  @spec open?(struct(), DateTime.t()) :: boolean()
  def open?(%{state: state, expires_at: %DateTime{} = expires_at}, %DateTime{} = now),
    do: state in @open and DateTime.after?(expires_at, now)

  def open?(_request, _now), do: false

  @doc """
  Whether `request` holds the slot past its time at `now`: what `:expire`
  moves.
  """
  @spec timed_out?(struct(), DateTime.t()) :: boolean()
  def timed_out?(%{state: state} = request, %DateTime{} = now),
    do: state in @open and not open?(request, now)

  def timed_out?(_request, _now), do: false

  @doc """
  Whether a terminal report from `credential_id` closes `request` at `now`: an
  open pending request, or an open claimed one that this credential claimed.
  """
  @spec closable_by?(struct(), term(), DateTime.t()) :: boolean()
  def closable_by?(%{state: :pending} = request, _credential_id, now), do: open?(request, now)

  def closable_by?(%{state: :claimed, claimed_by_credential_id: claimed_by} = request, id, now)
      when is_binary(id),
      do: claimed_by == id and open?(request, now)

  def closable_by?(_request, _credential_id, _now), do: false

  @doc false
  # The security event's target: the request.
  def target(request, _changeset), do: {"upgrade_request", request.id}

  @doc false
  # The security event's metadata. The allowlist of the event's type
  # (`KilnCMS.Security.InstanceEvent.metadata_keys/1`) keeps what belongs.
  def metadata(request, changeset) do
    %{
      "target_version" => request.target_version,
      "claim_id" => request.claim_id,
      "credential_id" =>
        Ash.Changeset.get_argument(changeset, :credential_id) ||
          request.claimed_by_credential_id,
      "outcome" => Ash.Changeset.get_argument(changeset, :outcome),
      "was" => changeset.context[:upgrade_request_was],
      "reason" =>
        if(changeset.context[:upgrade_request_released?] == true, do: "credential_revoked")
    }
  end

  @doc false
  # False for a claim that was answered with the row as it stood (the same
  # claim id again): nothing changed, so there is no event.
  def moved?(_request, changeset), do: changeset.context[:upgrade_request_replayed?] != true
end
