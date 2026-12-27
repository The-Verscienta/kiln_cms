defmodule KilnCMS.Security.UpdaterCredential do
  @moduledoc """
  The credential the updater presents (ADR 0121): the program outside the app
  that verifies a signed release and swaps the image. A request that carries
  it runs as `KilnCMS.Security.Updater`, which may read the open
  `KilnCMS.Security.UpgradeRequest`, claim it and write a
  `KilnCMS.Security.UpgradeReport`, and nothing else.

  It is a credential of its own and not a scope of
  `KilnCMS.Accounts.ApiKey`: an API key signs in as its owner, and this
  signs in as nobody. It keeps what an API key has.

  ## The token

  `kilnup_<8 hex>_<52 base32>`, made by `:mint` and returned **once**, in
  `credential.__metadata__.plaintext_token`. Only its SHA-256 is stored
  (`token_hash`), and no read returns that: every read action deselects it.
  The eight hex characters are random and separate from the secret; with the
  `kilnup_` in front they are `token_prefix`, which a list shows so an
  operator can tell two credentials apart. The secret is 32 random bytes.

  The token never starts with `kiln_`: `KilnCMSWeb.Plugs.ApiKeyAuth` routes
  on that prefix and answers `401` for a key it does not know.

  ## What bounds it

    * `expires_at`, required, in the future and at most `max_ttl_days/0`
      (365) days away: the longest lifetime the console offers for an API
      key. There is no credential that never expires.
    * `revoked_at`, set by `:revoke`. Revoking twice changes nothing and
      records nothing the second time.
    * `allowed_cidrs`: the IPv4 and IPv6 addresses and ranges it may be used
      from, with an API key's rules (`KilnCMS.Security.Cidr.allowable/1`, at
      most `max_allowed_cidrs/0`), empty for anywhere. Set at mint and never
      changed after.

  `KilnCMS.Security.UpdaterAuth` checks all three wherever the credential is
  presented, and writes `last_used_at` through `:touch_last_used`, at most
  once every `touch_interval_seconds/0` (a minute) per credential: the filter
  matches the row only when the last write is older than that.

  ## Instance-wide, and no person on the row

  No `multitenancy` block, and no reference to a user. Who minted or revoked
  a credential is in the instance security log (`updater_credential_minted`,
  `updater_credential_revoked`) and not on the row.

  ## Who may do what

    * a signed-in platform admin mints, revokes and reads. An API key does
      none of it, whatever its access and whoever owns it. Under a shared
      console origin (`KilnCMS.Accounts.ConsoleOrigin`) minting is refused
      and revoking is not;
    * the `:upgrades` system actor (`KilnCMS.Security.upgrades_system/0`)
      looks a live credential up by its token's hash and notes its use, for
      `KilnCMS.Security.UpdaterAuth`;
    * everyone else, the updater itself included, nothing.

  Not an API surface: absent from JSON:API, GraphQL and MCP.
  """
  use Ash.Resource,
    domain: KilnCMS.Security,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    # On purpose: the primary read deselects the token's hash, like every
    # other read here, so nothing that loads a credential carries it.
    primary_read_warning?: false

  alias KilnCMS.Security.Changes.Record
  alias KilnCMS.Security.UpdaterCredential.Changes

  # Kept apart from `KilnCMS.Accounts.ApiKey.prefix/0` (`kiln`): the API key
  # plug claims every bearer that starts with `kiln_`.
  @prefix "kilnup"

  @max_allowed_cidrs 100

  # The longest lifetime, from mint: what the console offers for an API key.
  @max_ttl_days 365

  # `last_used_at` is written at most this often per credential.
  @touch_interval_seconds 60

  postgres do
    table "updater_credentials"
    repo KilnCMS.Repo
  end

  actions do
    read :read do
      primary? true
      prepare build(deselect: [:token_hash])
    end

    # The System page's list: newest first.
    read :list do
      prepare build(sort: [inserted_at: :desc, id: :desc], deselect: [:token_hash])
    end

    # The credential a presented token names, when it is neither revoked nor
    # expired on the database's clock: `KilnCMS.Security.UpdaterAuth`'s
    # lookup. Writes nothing.
    read :live_by_token_hash do
      get? true

      argument :token_hash, :binary do
        allow_nil? false
        sensitive? true
      end

      filter expr(
               token_hash == ^arg(:token_hash) and is_nil(revoked_at) and
                 expires_at > fragment("(now() AT TIME ZONE 'UTC')")
             )

      prepare build(deselect: [:token_hash])
    end

    # The same judgement by id: `KilnCMS.Security.UpgradeRequest`'s `:claim`
    # asks it once it holds the request's lock, so a credential revoked
    # since the plug admitted it claims nothing. Writes nothing.
    read :live_by_id do
      get? true
      argument :id, :uuid, allow_nil?: false

      filter expr(
               id == ^arg(:id) and is_nil(revoked_at) and
                 expires_at > fragment("(now() AT TIME ZONE 'UTC')")
             )

      prepare build(deselect: [:token_hash])
    end

    create :mint do
      description "Mint a credential. The token is returned once, in metadata."
      accept [:name, :expires_at, :allowed_cidrs]

      # Its own networks, one spelling per entry, as an API key's.
      change {KilnCMS.Security.Changes.NormalizeCidrs,
              attribute: :allowed_cidrs, max: @max_allowed_cidrs}

      validate KilnCMS.Security.UpdaterCredential.Validations.Lifetime
      change Changes.GenerateToken

      # In the transaction. The name and how many networks, never the token,
      # its hash or the networks.
      change {Record,
              type: :updater_credential_minted,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # Judged on the locked row, so two revokes at once record one event.
    update :revoke do
      description "Revoke a credential at once. Revoking twice changes nothing."
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      change Changes.Revoke

      change {Record,
              type: :updater_credential_revoked,
              scope: :instance,
              mode: :in_transaction,
              when: &__MODULE__.revoked_now?/2,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # Bookkeeping: the credential just authenticated a request. The filter
    # matches the row at most once an interval, so a poll every few seconds,
    # or a second node, writes nothing. No event.
    update :touch_last_used do
      description "Note that a credential was just used, at most once per interval."
      accept []

      change filter(
               expr(
                 is_nil(revoked_at) and
                   (is_nil(last_used_at) or
                      last_used_at < ago(^@touch_interval_seconds, :second))
               )
             )

      change atomic_update(:last_used_at, expr(now()))
    end
  end

  policies do
    # Instance-wide, tenant-less: the global-role check, NOT `OrgAdmin`.
    # No API key, whatever its access and whoever owns it: minting, revoking
    # and listing are a signed-in person's, in the console.
    policy action([:read, :list, :mint, :revoke]) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # The lookup behind a presented token, the same judgement by id behind a
    # claim, and the note of a use: closed to every person and to the
    # updater.
    policy action([:live_by_token_hash, :live_by_id, :touch_last_used]) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :upgrades}
    end

    # Any action not named above matches no policy and is forbidden.
  end

  attributes do
    uuid_primary_key :id

    # A label, so an operator can tell credentials apart.
    attribute :name, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.Limits.line()
    end

    # SHA-256 of the token. Never returned by a read.
    attribute :token_hash, :binary do
      allow_nil? false
      sensitive? true
      public? false
    end

    # `kilnup_` and eight random hex characters: the start of the token, for
    # display. Not derived from the secret.
    attribute :token_prefix, :string do
      allow_nil? false
      public? true
      constraints max_length: 32
    end

    # The networks it may be used from; empty = anywhere. Set at mint
    # (normalised by `NormalizeCidrs`) and never updated.
    attribute :allowed_cidrs, {:array, :string} do
      allow_nil? false
      default []
      public? true
      # The cap users see is `NormalizeCidrs`' (after de-duplication, with its
      # own message); this backstop sits well above it.
      constraints max_length: 1000, items: [max_length: 64]
    end

    # Always expiring: see the moduledoc.
    attribute :expires_at, :utc_datetime_usec, allow_nil?: false, public?: true

    # Non-nil once revoked.
    attribute :revoked_at, :utc_datetime_usec, public?: true

    # When it last authenticated a request, to the minute. Nil = never.
    attribute :last_used_at, :utc_datetime_usec, public?: true

    timestamps()
  end

  identities do
    identity :unique_token_hash, [:token_hash]
  end

  @doc "What every token starts with, before its underscore."
  @spec prefix() :: String.t()
  def prefix, do: @prefix

  @doc "The most networks a credential may be bound to."
  @spec max_allowed_cidrs() :: pos_integer()
  def max_allowed_cidrs, do: @max_allowed_cidrs

  @doc "The longest a credential may live, in days from its mint."
  @spec max_ttl_days() :: pos_integer()
  def max_ttl_days, do: @max_ttl_days

  @doc "Seconds between two `last_used_at` writes for one credential."
  @spec touch_interval_seconds() :: pos_integer()
  def touch_interval_seconds, do: @touch_interval_seconds

  @doc """
  What is stored for `token`: its SHA-256. The one hashing of a token, for
  the mint and for the lookup.
  """
  @spec hash_token(String.t()) :: binary()
  def hash_token(token) when is_binary(token), do: :crypto.hash(:sha256, token)

  @doc false
  # The security event's target: the credential.
  def target(credential, _changeset), do: {"updater_credential", credential.id}

  @doc false
  # The security event's metadata. The allowlist of the event's type
  # (`KilnCMS.Security.InstanceEvent.metadata_keys/1`) keeps what belongs.
  def metadata(credential, _changeset) do
    %{
      "name" => credential.name,
      "cidrs" => length(credential.allowed_cidrs || [])
    }
  end

  @doc false
  # False for a revoke of a credential already revoked: nothing changed, so
  # there is no event.
  def revoked_now?(_credential, changeset),
    do: changeset.context[:updater_credential_revoked_now?] == true
end
