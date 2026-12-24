defmodule KilnCMS.Backups.DestinationConfig do
  @moduledoc """
  A backup destination a platform admin added (#2220): somewhere in-app
  backups copy their finished files, beside `BACKUP_DIR` and the env
  destination (`BACKUP_RCLONE_REMOTE`), which is not stored and never one of
  these rows (`KilnCMS.Backups.Destination`, decision E2).

  A row names an adapter by its `kind` (`c:Kiln.BackupDestination.kind/0`),
  and carries that adapter's fields (`fields/0`): the non-secret ones in
  `settings`, the `:secret` ones encrypted together in `secrets_encrypted`.
  A row whose adapter is no longer installed (its plugin removed) still
  reads, and can still be disabled, renamed or deleted; a backup records it
  as failed until it is.

  ## Secrets

  `secrets_encrypted` is a JSON object of the secret fields, encrypted with
  `KilnCMS.Keys.Vault` (`Changes.StoreSecrets`). It is `sensitive?`, not
  writable, not public, never read back into a form, and decrypted only by
  `to_config/1`, just before an adapter is called. A blank secret on update
  keeps the stored one. Its type is `KilnCMS.Keys.Vault.Ciphertext`, so
  `mix kiln.vault.reencrypt` walks it across a `SECRET_KEY_BASE` rotation; a
  ciphertext no key opens is `{:error, :undecryptable}`, and the admin
  enters the secrets again.

  ## Where it writes never changes

  The location settings (`KilnCMS.Backups.Destination.location_fields/1`:
  Local `path`; Rclone `remote_name` and `path`; S3 `endpoint`, `bucket`
  and `prefix`; SFTP `host`, `port`, `username` and `path`; WebDAV `url`
  and `username`) are fixed at create (critic change 2): retention on a destination deletes only
  what this installation recorded sending to that destination's key, so
  moving the key to another place would let it delete what it never sent
  there. Moving a destination is adding a new one. A new destination may not
  be, contain or sit inside the env remote or any other row
  (`Validations.AdapterSettings`).

  A plugin's kind has no location settings: its destination is held in
  place only when its adapter implements the optional
  `c:Kiln.BackupDestination.location/1` (#3118), by comparing where the
  stored settings and the edited ones write, and is compared for overlap
  only with destinations of its own kind.

  ## Instance-wide, platform admins only

  No `multitenancy` block, and people are gated on the global role
  (`KilnCMS.Accounts.Checks.PlatformAdmin`), never `OrgAdmin`. A platform
  admin reads, creates, updates and destroys destinations, each write audited
  in the instance security log. The backup pipeline reads them as the
  `:backups` system actor (`:read` and `:enabled` only) and records a Test's
  result (`:record_test_result`, the system actor's alone). Not exposed
  through JSON:API, GraphQL or MCP.

  While the console shares an origin with several organizations' sites, or
  that can't be told, `:create`, `:update`, `:trust_host_key` and
  `:adopt_directories` are refused (`Validations.ConsoleOrigin`; threat
  model, residual 16).

  ## At most eight enabled

  The step chain holds the cluster's backup lock through every destination,
  one after another (decision E8). A save that enables one counts the
  others under a transaction-scoped advisory lock (`Changes.EnabledCap`), so
  two at once can't both take the last place (#2952).

  ## An SFTP destination's host key

  `host_key` (#2222, ADR 0079) is the server key a platform admin confirmed
  for an SFTP destination: `%{"algorithm", "fingerprint", "how",
  "trusted_at"}`, or `nil` until they do. It is not one of the settings, so
  no `:update` can change it: only `:trust_host_key`, a platform admin's
  alone and audited as `backup_destination_host_key_trusted` with the key it
  replaced. An SFTP destination can't be enabled while it has none
  (`Validations.AdapterSettings`). `to_config/1` passes it to the adapter in
  the settings, under keys no form can set.

  A passing Test records the fingerprint it verified
  (`last_test_fingerprint`, #3427), and a contact the server refused for
  offering another key stamps `host_key_refused_at`
  (`:record_host_key_refused`, the `:backups` system actor's alone).
  Retention reads both to tell two nested SFTP destinations apart
  (`KilnCMS.Backups.Retention.prune_blocker/3`).

  ## A stale save is refused

  `:update` writes only while the row's `updated_at` is the one the caller
  read (`Changes.UnchangedSinceRead`, #2952): an edit form opened before
  another save fails with `Ash.Error.Changes.StaleRecord`. Neither a Test's
  result nor a reorder (`:reorder`, `position` only) moves `updated_at`, so
  neither makes an open form stale.

  ## Adopted backup directories

  Retention on a destination deletes only backups that an in-app backup of
  this node's backup directory (`.kiln-dir-id`) sent there
  (`KilnCMS.Backups.Retention.run_on_destination/3`). `adoptions` lets a
  platform admin hand this server the backups another directory sent, once
  the server that wrote them is retired or this installation moved here
  (`:adopt_directories`, `Changes.Adopt`). Each entry is
  `%{"dir_id" => id, "adopted_by" => ids, "adopted_at" => iso8601}`:
  `adopted_by` is every backup directory a live node reported when it was
  adopted, and the adoption counts only on a node whose `.kiln-dir-id` is
  one of them. A database restored on another server, whose directory has
  an id of its own, inherits no adoption.
  """
  use Ash.Resource,
    domain: KilnCMS.Backups,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups.DestinationConfig.{Audit, Changes, Validations}
  alias KilnCMS.Keys.Vault

  @max_enabled 8
  @max_adoptions 50

  @editable [:name, :enabled, :position, :settings, :prune]

  postgres do
    table "backup_destinations"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    # What the step chain sends to, in order.
    read :enabled do
      filter expr(enabled == true)
      prepare build(sort: [position: :asc, inserted_at: :asc, id: :asc])
    end

    create :create do
      primary? true
      accept [:kind | @editable]

      # The `:secret` fields, by name. Blank or missing values are none.
      argument :secrets, :map, sensitive?: true, default: %{}

      validate Validations.ConsoleOrigin
      change Changes.Normalize, only_when_valid?: true
      change Changes.StoreSecrets, only_when_valid?: true
      validate Validations.AdapterSettings, only_when_valid?: true
      change Changes.EnabledCap, only_when_valid?: true

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_created,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.created/2}
    end

    # `kind` is not accepted: an adapter's settings mean nothing to another.
    update :update do
      primary? true
      accept @editable
      require_atomic? false

      argument :secrets, :map, sensitive?: true, default: %{}

      validate Validations.ConsoleOrigin

      # A stale record (a form opened before someone else's save) is
      # refused, never written over (#2952).
      change Changes.UnchangedSinceRead
      change Changes.Normalize, only_when_valid?: true
      change Changes.StoreSecrets, only_when_valid?: true
      validate Validations.AdapterSettings, only_when_valid?: true
      change Changes.EnabledCap, only_when_valid?: true

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_changed,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.changed/2,
              when: &Audit.changed?/2}
    end

    # The arrows' renumbering (#2952): `position` only, with no stale check
    # and `updated_at` left where it was, so moving rows doesn't make an edit
    # form open on one of them stale. Audited as a change, as before.
    update :reorder do
      accept [:position]
      require_atomic? false

      change Changes.KeepUpdatedAt

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_changed,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.changed/2,
              when: &Audit.changed?/2}
    end

    destroy :destroy do
      primary? true
      require_atomic? false

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_deleted,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.deleted/2}
    end

    # Another backup directory's backups handed to this server's retention
    # (`Changes.Adopt`). Only `adoptions` changes: not the edit form's
    # action, so a Save can't overwrite them, and `updated_at` stays, so an
    # open edit form isn't made stale.
    update :adopt_directories do
      accept []
      require_atomic? false

      # Backup-directory ids to adopt, and to stop adopting.
      argument :adopt, {:array, :string}, default: []
      argument :release, {:array, :string}, default: []

      validate Validations.ConsoleOrigin
      change Changes.Adopt
      change Changes.KeepUpdatedAt

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_adoptions_changed,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.adoptions/2,
              when: &Audit.adoptions_changed?/2}
    end

    # A platform admin trusting an SFTP server's host key (#2222, ADR 0079),
    # from a scan (`KilnCMS.Backups.scan_destination_host_key/2`).
    # `previous_fingerprint` is what was stored when the scan began: the
    # write is refused as stale if another admin trusted a key since.
    update :trust_host_key do
      accept []
      require_atomic? false

      argument :algorithm, :string, allow_nil?: false
      argument :fingerprint, :string, allow_nil?: false
      argument :how, :atom, allow_nil?: false, constraints: [one_of: [:scanned, :entered]]
      argument :previous_fingerprint, :string

      # The server and login the key was read from
      # (`Sftp.Target.server/1` at scan time): refused unless the row still
      # names them.
      argument :scanned_for, :map, allow_nil?: false

      validate Validations.ConsoleOrigin
      change Changes.TrustHostKey
      change Changes.KeepUpdatedAt

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_host_key_trusted,
              scope: :instance,
              mode: :in_transaction,
              target: &Audit.target/2,
              metadata: &Audit.host_key_trusted/2}
    end

    # A Test's outcome (`KilnCMS.Backups.test_destination/2`), recorded after
    # the adapter call and outside its transaction. The `:backups` system
    # actor's alone, so no person can mark a destination as tested. The
    # platform admin who pressed Test is the event's actor, passed in the
    # changeset context by `test_destination/2`.
    update :record_test_result do
      accept []
      require_atomic? false

      argument :ok, :boolean, allow_nil?: false
      argument :error, :string
      argument :node, :string

      # The SFTP host key fingerprint the Test connected under (#3427), and
      # when it began: a Test proves only the key it verified, from its start.
      argument :fingerprint, :string
      argument :started_at, :utc_datetime_usec

      change Changes.SetTestResult
      change Changes.KeepUpdatedAt

      change {KilnCMS.Security.Changes.Record,
              type: :backup_destination_tested,
              scope: :instance,
              mode: :in_transaction,
              user: &Audit.tested_by/2,
              target: &Audit.target/2,
              metadata: &Audit.tested/2}
    end

    # An SFTP server refused for offering another key than the trusted one
    # (#3427), on any contact: a backup, retention, a Test. Stamped only
    # while the row still trusts `fingerprint`, the key that contact
    # expected, so a refusal of a key since replaced changes nothing, and
    # never back past a later refusal. `refused_at` is when it was refused,
    # for a stamp written late (#3767); now when not given. The
    # `:backups` system actor's alone (`Sftp.HostKeyAlert.refused/2`); the
    # security event is `Sftp.HostKeyAlert.mismatch/4`'s.
    update :record_host_key_refused do
      accept []
      require_atomic? false

      argument :fingerprint, :string, allow_nil?: false
      argument :refused_at, :utc_datetime_usec

      change Changes.RecordHostKeyRefused
      change Changes.KeepUpdatedAt
    end
  end

  policies do
    # Instance-wide and tenant-less: the global role, never `OrgAdmin`. The
    # backup pipeline and the form's own checks (the cap, overlap) read as the
    # `:backups` system actor, narrowed to the two reads they use.
    policy action_type(:read) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin

      forbid_unless action([:read, :enabled])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # A platform admin manages destinations; the pipeline never does.
    policy action([:create, :update, :reorder, :destroy, :adopt_directories]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # A platform admin, and never the pipeline: no system actor may decide
    # which server a backup trusts (#2222).
    policy action(:trust_host_key) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # Only `test_destination/2` records a Test, as the system actor, after
    # reading the row as the admin who asked.
    policy action(:record_test_result) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end

    # Only the SFTP adapter's refused contact (`Sftp.HostKeyAlert.refused/2`),
    # as the system actor: a person could otherwise clear or keep a proof.
    policy action(:record_host_key_refused) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :backups}
    end
  end

  attributes do
    uuid_primary_key :id

    attribute :name, :string do
      allow_nil? false
      constraints max_length: 80
      public? true
    end

    # The adapter's `kind/0`. Kept when the adapter is uninstalled.
    attribute :kind, :string do
      allow_nil? false
      constraints max_length: 32, match: ~r/\A[a-z0-9_]{1,32}\z/
      public? true
    end

    attribute :enabled, :boolean do
      allow_nil? false
      default true
      public? true
    end

    # Order in the step chain, ascending; ties by creation.
    attribute :position, :integer do
      allow_nil? false
      default 0
      constraints min: 0, max: 10_000
      public? true
    end

    # The adapter's non-secret fields, by name. Never a secret
    # (`Validations.AdapterSettings` refuses a `:secret` field here).
    attribute :settings, :map do
      allow_nil? false
      default %{}
      public? true
    end

    # Set only by `Changes.StoreSecrets`: the JSON object of the `:secret`
    # fields, vault-encrypted. `nil` is "no secrets".
    attribute :secrets_encrypted, KilnCMS.Keys.Vault.Ciphertext do
      sensitive? true
      writable? false
      public? false
    end

    # Retention on this destination after each upload (decision E4).
    attribute :prune, :boolean do
      allow_nil? false
      default true
      public? true
    end

    # Other backup directories whose backups retention here may delete
    # (`:adopt_directories`, see the moduledoc).
    attribute :adoptions, {:array, :map} do
      allow_nil? false
      default []
      public? true
    end

    # The SFTP host key a platform admin trusted (#2222): written only by
    # `:trust_host_key`, never part of `settings`.
    attribute :host_key, :map, public?: true

    attribute :last_tested_at, :utc_datetime_usec, public?: true
    attribute :last_test_ok, :boolean, public?: true

    # Redacted of the destination's secrets and cut by `Changes.SetTestResult`.
    attribute :last_test_error, :string do
      constraints max_length: KilnCMS.Limits.line()
      public? true
    end

    # The node the Test ran on: a Local destination is checked on the node
    # that runs the call, and another node may see another disk.
    attribute :last_test_node, :string do
      constraints max_length: KilnCMS.Limits.identifier()
      public? true
    end

    # The SFTP host key fingerprint a passing Test verified (#3427), `nil`
    # for a failed Test, another kind, or a Test recorded before it existed.
    attribute :last_test_fingerprint, :string do
      constraints max_length: 100
      public? true
    end

    # When an SFTP contact last met another key than the trusted one, while
    # that key was still trusted (#3427, `:record_host_key_refused`).
    attribute :host_key_refused_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  identities do
    identity :unique_name, [:name]
  end

  @doc "How many destinations may be enabled at once (decision E8)."
  @spec max_enabled() :: pos_integer()
  def max_enabled, do: @max_enabled

  @doc "The most backup directories one destination may adopt."
  @spec max_adoptions() :: pos_integer()
  def max_adoptions, do: @max_adoptions

  @doc """
  The backup directories whose backups retention on a destination with
  `adoptions` may delete, on a node whose own directory is `current`:
  `current` itself, and each adopted directory whose `adopted_by` names
  `current`. `[]` when `current` is nil: a node with no backup-directory id
  deletes nothing.
  """
  @spec owners(String.t() | nil, [map()] | nil) :: [String.t()]
  def owners(nil, _adoptions), do: []

  def owners(current, adoptions) when is_binary(current) do
    adopted =
      for %{"dir_id" => id, "adopted_by" => by} <- adoptions || [],
          is_binary(id) and is_list(by) and current in by,
          do: id

    Enum.uniq([current | adopted])
  end

  @doc "The key a destination's results are recorded under: `\"dest:<id>\"`."
  @spec key(%__MODULE__{} | String.t()) :: String.t()
  def key(%__MODULE__{id: id}), do: key(id)
  def key(id) when is_binary(id), do: "dest:" <> id

  @doc """
  The `Kiln.BackupDestination.Config` an adapter is called with for
  `destination`, its secrets decrypted now. `{:error, :undecryptable}` when
  no key opens them (`SECRET_KEY_BASE` changed with no
  `PREVIOUS_SECRET_KEY_BASE`, or a database restored under another key).
  """
  @spec to_config(%__MODULE__{}) :: {:ok, Config.t()} | {:error, :undecryptable}
  def to_config(%__MODULE__{} = destination) do
    with {:ok, secrets} <- decrypt_secrets(destination.secrets_encrypted) do
      {:ok,
       %Config{
         id: destination.id,
         key: destination.id && key(destination),
         kind: destination.kind,
         settings: with_host_key(destination),
         secrets: secrets
       }}
    end
  end

  # An SFTP destination's trusted key travels in the settings, under keys
  # `Validations.AdapterSettings` refuses from any form (#2222).
  defp with_host_key(%__MODULE__{kind: "sftp", host_key: %{} = host_key} = destination) do
    Map.merge(destination.settings || %{}, %{
      KilnCMS.Backups.Destination.Sftp.algorithm_key() => host_key["algorithm"],
      KilnCMS.Backups.Destination.Sftp.fingerprint_key() => host_key["fingerprint"]
    })
  end

  defp with_host_key(destination), do: destination.settings || %{}

  @doc """
  The secret fields `ciphertext` holds: `%{}` for none,
  `{:error, :undecryptable}` when no key opens it or it is not a JSON
  object of strings.
  """
  @spec decrypt_secrets(binary() | nil) ::
          {:ok, %{optional(String.t()) => String.t()}} | {:error, :undecryptable}
  def decrypt_secrets(nil), do: {:ok, %{}}

  def decrypt_secrets(ciphertext) when is_binary(ciphertext) do
    with {:ok, json} <- Vault.decrypt(ciphertext),
         {:ok, %{} = secrets} <- Jason.decode(json),
         true <- Enum.all?(secrets, fn {_name, value} -> is_binary(value) end) do
      {:ok, secrets}
    else
      _ -> {:error, :undecryptable}
    end
  end

  @doc false
  # The one place secrets are encrypted: a JSON object of strings, or `nil`
  # for none.
  @spec encrypt_secrets(%{optional(String.t()) => String.t()}) :: binary() | nil
  def encrypt_secrets(secrets) when map_size(secrets) == 0, do: nil

  def encrypt_secrets(secrets) when is_map(secrets),
    do: secrets |> Jason.encode!() |> Vault.encrypt()
end
