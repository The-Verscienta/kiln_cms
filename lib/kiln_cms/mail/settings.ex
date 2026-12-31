defmodule KilnCMS.Mail.Settings do
  @moduledoc """
  Singleton instance-wide mail settings: the DKIM key reference and the
  operator-facing direct-delivery state (server IP, last DNS verification).

  Key material follows the provider model (`KilnCMS.Keys`): this row stores
  *which* provider and its config, plus the non-secret public key — always in
  the database regardless of provider, so the DNS TXT record display and
  verification work the same for env/file/database keys. Only the database
  provider persists the private key here. The key and its source are sealed in
  `sealed_dkim_source`, and `KilnCMS.Mail.KeySource` says what that is worth. Up to
  1.19.0 the key was in `dkim_private_key_encrypted`, which those releases read. It is
  empty once the key is rotated or accepted.

  The row is created lazily (`KilnCMS.Mail.ensure_settings!/0`) and unique by
  the constant `singleton` column.
  """
  use Ash.Resource,
    domain: KilnCMS.Mail,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer]

  postgres do
    table "mail_settings"
    repo KilnCMS.Repo

    # The provider set is enforced in the Ash layer (`one_of` below), but Ash
    # casts this column to an atom on *read*, so an out-of-band write of any
    # other string would crash every read of the singleton — taking down the
    # whole outbound-mail pipeline. A DB-level CHECK makes the bad write
    # impossible in the first place.
    check_constraints do
      check_constraint :dkim_key_provider, "dkim_key_provider_must_be_known",
        check: "dkim_key_provider IN ('database', 'env', 'file')"
    end

    # Changes nothing on the way up. A rollback runs `down` before the older migration
    # that drops `sealed_dkim_source`, and stops there while the column holds the only
    # copy of a key. `direction()` keeps it out of the way when a later migration
    # changes or removes this statement: that one runs `down` on its way up.
    custom_statements do
      statement :keep_the_sealed_dkim_key_on_rollback do
        code? true
        up ":ok"

        down """
        if direction() == :down do
          %{rows: [[stored]]} =
            repo().query!(\"\"\"
            SELECT count(*) FROM mail_settings
            WHERE dkim_key_provider = 'database'
              AND sealed_dkim_source IS NOT NULL
              AND dkim_private_key_encrypted IS NULL
            \"\"\")

          if stored > 0 do
            raise \"\"\"
            Rolling back further would destroy the only copy of the mail signing key
            (mail_settings.sealed_dkim_source). Nothing changed.

            To go back to an earlier release, change the image and leave this migration in
            place: that release runs with it, and sends mail unsigned until you upgrade again.
            See "If you roll back" in docs/direct-email-delivery.md.
            \"\"\"
          end
        end
        """
      end
    end
  end

  actions do
    defaults [:read]

    # Lazy get-or-create; all real state arrives via the update actions.
    create :init do
      accept []
    end

    # Generate a database-provider key. From the env/file providers this
    # switches back to :database (with fresh material); with a database key
    # already present it refuses — use :rotate_dkim, which is the same
    # operation minus the guard, so the intent is explicit in the audit trail.
    update :generate_dkim do
      accept []
      require_atomic? false
      # The row as it is now: a page may hold an old copy, and Ash drops a change that
      # equals the copy, which would leave another node's key in place.
      change get_and_lock_for_update()
      change KilnCMS.Mail.Settings.Changes.GenerateDkim
    end

    update :rotate_dkim do
      accept []
      require_atomic? false
      change get_and_lock_for_update()
      change {KilnCMS.Mail.Settings.Changes.GenerateDkim, rotate: true}
    end

    # Point the DKIM key at an env var or file. Checks the source, derives
    # the public key from what it finds, and rotates the selector only when
    # the key material actually changed.
    update :configure_key_source do
      accept []
      require_atomic? false

      argument :provider, :atom do
        allow_nil? false
        constraints one_of: [:env, :file]
      end

      argument :config, :map, default: %{}

      change get_and_lock_for_update()
      change KilnCMS.Mail.Settings.Changes.ConfigureKeySource
    end

    # Accept the key the row names, by the id worked out from it, for one Kiln isn't
    # known to have saved (`KilnCMS.Release.trust_dkim_key/1`).
    update :trust_dkim do
      accept []
      require_atomic? false

      argument :key_id, :string,
        allow_nil?: false,
        constraints: [max_length: KilnCMS.Limits.identifier()]

      change get_and_lock_for_update()
      change KilnCMS.Mail.Settings.Changes.TrustDkim

      change {KilnCMS.Security.Changes.Record,
              type: :provenance_key_trusted,
              scope: :instance,
              mode: :in_transaction,
              target: &__MODULE__.target/2,
              metadata: &__MODULE__.metadata/2}
    end

    update :set_server_ip do
      accept [:server_ip]
      require_atomic? false
      validate KilnCMS.Mail.Settings.Validations.ServerIp
    end

    update :record_verification do
      accept [:verification_results]
      require_atomic? false
      change set_attribute(:last_verified_at, &DateTime.utc_now/0)
    end
  end

  policies do
    # PLATFORM-admin only, NOT a per-org tier (#419): this is an instance-wide
    # singleton (DKIM key, relay credentials) with no `multitenancy` block, so
    # it must gate on the global `User.role` — an `OrgAdmin` check would
    # resolve a tenant-less subject to the default org and let a default-org
    # membership admin rewrite mail config for every site.
    #
    # The delivery pipeline (`KilnCMS.Mail.dkim_config/0`) and the DNS checks
    # read this singleton with no actor of their own, and `ensure_settings!/0`
    # inserts the empty row on first use. Both run as `KilnCMS.Mail.system/0`
    # (#1659), admitted by name and narrowed to `:read` and `:init` inside this
    # policy (Ash ANDs policies, so a second one could not lift this one's
    # refusal). Generating, rotating or re-sourcing the DKIM key, and setting
    # the server IP, stay platform-admin. `:init` accepts no attributes.
    policy action([
             :read,
             :init,
             :generate_dkim,
             :rotate_dkim,
             :configure_key_source,
             :set_server_ip,
             :record_verification
           ]) do
      authorize_if KilnCMS.Accounts.Checks.PlatformAdmin

      forbid_unless action([:read, :init])
      authorize_if {KilnCMS.Checks.SystemActor, subsystem: :mail}
    end

    # The operator's at a shell on the server, and nobody's in the console, as
    # `KilnCMS.Provenance.Settings`' `:trust`.
    policy action(:trust_dkim) do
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

    attribute :dkim_selector, :string,
      public?: true,
      constraints: [max_length: KilnCMS.Limits.identifier()]

    attribute :dkim_key_provider, :atom do
      allow_nil? false
      default :database
      constraints one_of: [:database, :env, :file]
      public? true
    end

    # Provider-specific pointer (%{"var" => ...} / %{"path" => ...}); never
    # key material. Empty for the database provider.
    attribute :dkim_key_provider_config, :map, allow_nil?: false, default: %{}, public?: true

    # Only a key from release 1.19.0 or earlier.
    attribute :dkim_private_key_encrypted, KilnCMS.Keys.Vault.Ciphertext do
      sensitive? true
      writable? false
    end

    # `KilnCMS.Mail.KeySource`. `nil` until a key is generated, rotated or accepted by a
    # release after 1.19.0.
    attribute :sealed_dkim_source, KilnCMS.Keys.Vault.Seal do
      sensitive? true
      writable? false
    end

    # The DKIM TXT record's p= value (base64 SubjectPublicKeyInfo DER).
    attribute :dkim_public_key, :string, public?: true

    # Operator-entered public IP; drives the SPF suggestion and PTR check.
    attribute :server_ip, :string, public?: true

    attribute :last_verified_at, :utc_datetime_usec, public?: true
    attribute :verification_results, :map, public?: true

    timestamps()
  end

  identities do
    identity :singleton_row, [:singleton]
  end

  @doc false
  def target(row, _changeset), do: {"mail_settings", row.id}

  @doc false
  # Only a shell on the server gets this far, and there is nobody to name there.
  def metadata(row, _changeset) do
    {:ok, %{key_id: key_id}} = KilnCMS.Mail.KeySource.identify(row)
    %{key_id: key_id, via: "release"}
  end
end
