defmodule KilnCMS.Provenance.Settings do
  @moduledoc """
  The instance's generated content-signing key (#1929): one row, written once.

  Provenance is on by default from 1.7, and signing needs a key. An operator
  can still mount one (`KILN_PROVENANCE_KEY_FILE`, or the
  `KILN_PROVENANCE_PRIVATE_KEY` variable the compiled config names), and that
  wins. A fresh install that sets neither gets one from `/setup`: an RSA-2048
  PEM generated here and stored sealed under `secret_key_base`
  (`KilnCMS.Keys.Vault.seal/1`) in `sealed_private_key`, and rotated with it by
  `mix kiln.vault.reencrypt`.

  Releases up to 1.18.1 stored it in `private_key_encrypted` instead. Such a key is
  refused (`KilnCMS.Provenance.StoredRsaKey`) until an operator has it accepted by
  its id, which is what `:trust` does. That column is empty from then on. It can't
  be `NULL`, and it stays because those releases read it.

  There is no rotate action on purpose. The row holds one key, and history
  anchors, checkpoints and version signatures rest on it as well as manifests.
  An operator who wants another key mounts it: this one then stays here, and
  `KilnCMS.Provenance.KeyRegistry` lists it as retired, so what it signed keeps
  verifying, once it is accepted if it came from an earlier release. If no secret
  opens it any more, register its public half (`public_key_pem`) only after
  checking its key id against a copy kept outside the database
  (`docs/provenance.md`). The ML-DSA-65 keys are in
  `KilnCMS.Provenance.SigningKey`, which has a `:rotate`.

  The one thing that removes the row is the staging scrub
  (`KilnCMS.Staging.Scrub`, #2974): on a clone of production it deletes it,
  and `KilnCMS.Provenance.GenerateKeyWorker` generates staging's own once
  staging serves, so staging signs as itself and never as production.

  Instance-wide and tenant-less, so platform-admin only, like
  `KilnCMS.Mail.Settings`. Signing reads the row as the system
  (`KilnCMS.Provenance.stored_key/0`).
  """
  use Ash.Resource,
    domain: KilnCMS.Firing,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  alias KilnCMS.Provenance.Settings.Changes

  postgres do
    table "provenance_settings"
    repo KilnCMS.Repo
  end

  actions do
    defaults [:read]

    # Generates the key. A second call fails on the singleton identity: a key
    # that signed manifests is never silently replaced.
    create :generate do
      accept []
      change Changes.GenerateKey
    end

    # Accept the stored key, named by the id worked out from it. For one that is
    # refused (`KilnCMS.Release.trust_provenance_rsa_key/1`).
    update :trust do
      accept []
      require_atomic? false

      argument :key_id, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      change get_and_lock_for_update()
      change Changes.TrustKey

      change {KilnCMS.Security.Changes.Record,
              type: :provenance_key_trusted,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end
  end

  policies do
    # PLATFORM-admin only: tenant-less, like `Mail.Settings` (#419). `/setup`
    # generates the key as the admin it has just created.
    policy action([:read, :generate]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin
    end

    # The operator's at a shell on the server, and nobody's in the console: a
    # platform admin's account must not be enough to have a key accepted.
    policy action(:trust) do
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :release_provenance_keys}
    end

    # Any action not named above matches no policy and is forbidden.
  end

  attributes do
    uuid_primary_key :id

    # Constant column backing the unique "there is one row" identity.
    attribute :singleton, :integer do
      allow_nil? false
      default 0
      writable? false
    end

    # Only a key from release 1.18.1 or earlier. Otherwise empty (`<<>>`).
    attribute :private_key_encrypted, KilnCMS.Keys.Vault.Ciphertext do
      allow_nil? false
      sensitive? true
      writable? false
    end

    # `nil` until a key from an earlier release is accepted.
    attribute :sealed_private_key, KilnCMS.Keys.Vault.Seal do
      sensitive? true
      writable? false
    end

    # `sha256:<hex>` over the SPKI DER, as manifests name it.
    attribute :key_id, :string,
      allow_nil?: false,
      public?: true,
      writable?: false,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    # An RSA-2048 public key PEM is about 450 bytes.
    attribute :public_key_pem, :string,
      allow_nil?: false,
      public?: true,
      writable?: false,
      constraints: [max_length: KilnCMS.Limits.paragraph()]

    timestamps()
  end

  identities do
    identity :singleton_row, [:singleton]
  end

  @doc false
  def target(row, _changeset), do: {"provenance_settings", row.id}

  @doc false
  # Only a shell on the server gets this far, and there is nobody to name there.
  def metadata(row, _changeset), do: %{key_id: row.key_id, via: "release"}
end
