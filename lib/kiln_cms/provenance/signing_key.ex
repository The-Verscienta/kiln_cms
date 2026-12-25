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

  ## What a row is trusted for

  The private half is sealed under `SECRET_KEY_BASE` (`KilnCMS.Keys.Vault`),
  as the RSA key's is. It is nullable, so a retired key's can be erased.

  The public half is in the clear, for an operator to read, and that would let
  anyone who can write to the database plant a key of their own and have Kiln
  publish it and vouch for what it signs. So `sealed_public_key` holds the
  algorithm and the key again, sealed the same way, and
  `KilnCMS.Provenance.StoredKeys` ignores a row whose two copies disagree.
  Writing a row that passes takes `SECRET_KEY_BASE`.

  The seal covers the public half and its algorithm. It says nothing about
  `status`, nor about the private half: `KilnCMS.Provenance.MlDsaKey` checks
  that it derives the sealed public key before anything is signed with it.

  Instance-wide and tenant-less, so platform-admin only, like
  `KilnCMS.Provenance.Settings`. The staging scrub deletes every row.
  """
  use Ash.Resource,
    domain: KilnCMS.Firing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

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
      change KilnCMS.Provenance.SigningKey.Changes.GenerateKey
    end
  end

  policies do
    # PLATFORM-admin only: tenant-less, like `Provenance.Settings`.
    policy always() do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end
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

    attribute :private_key_encrypted, KilnCMS.Keys.Vault.Ciphertext do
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
    attribute :sealed_public_key, KilnCMS.Keys.Vault.Ciphertext do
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
end
