defmodule KilnCMS.Provenance.SigningKey do
  @moduledoc """
  A generated ML-DSA-65 content-signing key (#3829), one row per key.

  A table of its own rather than columns on `KilnCMS.Provenance.Settings`:
  that row is a singleton with an RSA key in it, an install that mounts its RSA
  key has no such row, and a rotated key's public half has to outlive the
  rotation. One row per algorithm is `:active`; the others are `:retired` and
  only verify.

  `/setup` makes one beside the RSA key, and an install that already has its
  RSA key gets one from `KilnCMS.Provenance.GenerateMlDsaKeyWorker`.
  `KilnCMS.Provenance.MlDsaKey` decides whether the active one signs: a mounted
  key takes its place.

  ## Rotating and forgetting

  `:rotate` makes a new key and retires the active one, in one transaction with
  its entry in the instance security log. It names the key it replaces by its
  row's id, so a second press or a stale page replaces nothing, and a row whose
  `key_id` was altered can be replaced too. The retired row keeps both
  copies of its public half and goes on verifying; its private half is erased,
  so a rotation can't be undone. It doesn't revoke the old key
  (`KilnCMS.Provenance.KeyRegistry`), nor seal its public half again: a row that
  failed its check before still does.

  `:forget` deletes a retired row whose sealed public half opens with none of
  the configured secrets, and no other. Such a row verifies nothing itself, and
  `KilnCMS.Keys.Reencrypt` would report it for ever. Until it is deleted, the
  right old secret still brings it back.

  `KilnCMS.Provenance.MlDsaKey.rotate/2` and `forget/2` are the way in, for the
  console and for `KilnCMS.Release.rotate_provenance_signing_key/1` and
  `forget_provenance_signing_key/1`. Neither action is on any API.

  ## What a row is trusted for

  The private half is sealed under `SECRET_KEY_BASE` (`KilnCMS.Keys.Vault`),
  as the RSA key's is. It is nullable, because a retired key's is erased.

  The public half is in the clear, for an operator to read, and that would let
  anyone who can write to the database plant a key of their own and have Kiln
  publish it and vouch for what it signs. So `sealed_public_key` holds the
  algorithm and the key again, sealed (`KilnCMS.Keys.Vault.seal/1`), and
  `KilnCMS.Provenance.StoredKeys` ignores a row whose two copies disagree.
  Writing a row that passes takes `SECRET_KEY_BASE`.

  The seal covers the public half and its algorithm. It says nothing about
  `status`, nor about the private half: `KilnCMS.Provenance.MlDsaKey` checks
  that it derives the sealed public key before anything is signed with it.

  Instance-wide and tenant-less, so platform-admin only, like
  `KilnCMS.Provenance.Settings`. The one other actor is
  `KilnCMS.Provenance.MlDsaKey.shell/0`, an operator at a shell on the server,
  who may rotate and forget here, and `:trust` there. The staging scrub deletes every row.
  """
  use Ash.Resource,
    domain: KilnCMS.Firing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Provenance.SigningKey.Changes
  alias KilnCMS.Security.Changes.Record

  postgres do
    table "provenance_signing_keys"
    repo KilnCMS.Repo

    # SQL for the partial `:one_active_per_alg` identity.
    identity_wheres_to_sql one_active_per_alg: "status = 'active'"
  end

  actions do
    defaults [:read]

    # Takes no input: the key is made here. A second one while one is active
    # fails on `:one_active_per_alg`, so an active key is never replaced.
    create :generate do
      accept []
      change Changes.GenerateKey
    end

    # Replace the active key whose row `replaced_id` names. The hooks run in
    # this order, in the insert's transaction: whatever fails, the old key stays.
    create :rotate do
      accept []

      argument :replaced_id, :uuid, allow_nil?: false

      change Changes.CheckRotation
      change Changes.GenerateKey
      change Changes.RetireReplaced

      change {Record,
              type: :provenance_key_rotated,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    # Delete a retired key nothing can open any more.
    destroy :forget do
      require_atomic? false
      change get_and_lock_for_update()
      change Changes.CheckForgettable

      change {Record,
              type: :provenance_key_forgotten,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end
  end

  policies do
    # PLATFORM-admin only: tenant-less, like `Provenance.Settings`.
    policy action([:read, :generate]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # A signed-in platform admin's, never their API key's, or the operator's at
    # a shell on the server.
    policy action([:rotate, :forget]) do
      forbid_if AshAuthentication.Checks.UsingApiKey
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :release_provenance_keys}
    end

    # Any action not named above matches no policy and is forbidden.
  end

  attributes do
    uuid_primary_key :id

    # As a manifest names it (`KilnCMS.Keys.Signing.alg/1`).
    attribute :alg, :string,
      allow_nil?: false,
      public?: true,
      writable?: false,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # `sha256:<hex>` over the SPKI DER. For people: the registry works it out
    # from the key again.
    attribute :key_id, :string,
      allow_nil?: false,
      public?: true,
      writable?: false,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # Sealed, not only encrypted: it opens only with `Vault.unseal/1`.
    attribute :private_key_encrypted, KilnCMS.Keys.Vault.Seal do
      sensitive? true
      writable? false
    end

    # An ML-DSA-65 public key PEM is about 2,700 bytes.
    attribute :public_key_pem, :string,
      allow_nil?: false,
      public?: true,
      writable?: false,
      constraints: [max_length: KilnCMS.Limits.paragraph()]

    # `KilnCMS.Provenance.StoredKeys.seal/1`. See "What a row is trusted for".
    attribute :sealed_public_key, KilnCMS.Keys.Vault.Seal do
      allow_nil? false
      sensitive? true
      writable? false
    end

    attribute :status, :atom do
      allow_nil? false
      default :active
      constraints one_of: [:active, :retired]
      public? true
      writable? false
    end

    attribute :retired_at, :utc_datetime_usec, public?: true, writable?: false

    timestamps()
  end

  identities do
    identity :unique_key_id, [:key_id]
    identity :one_active_per_alg, [:alg], where: expr(status == :active)
  end

  @doc false
  # The security event's target: the new key's row, or the one deleted.
  def target(row, _changeset), do: {"provenance_signing_key", row.id}

  @doc false
  # What the security event says. Who did it is on the event itself, except at
  # a shell on the server, where there is nobody to name. The ids are columns in
  # the clear, so on an altered row they can be anything:
  # `Security.Changes.SanitizeMetadata` trims, cuts or drops them, and the event
  # is written whatever they hold.
  def metadata(row, changeset) do
    ids =
      case changeset.action.name do
        :rotate ->
          %{
            old_key_id: Changes.RetireReplaced.replaced_key_id(changeset),
            new_key_id: row.key_id
          }

        :forget ->
          %{key_id: row.key_id}
      end

    case changeset.context[:private][:actor] do
      %KilnCMS.SystemActor{} -> Map.put(ids, :via, "release")
      _person -> ids
    end
  end
end
