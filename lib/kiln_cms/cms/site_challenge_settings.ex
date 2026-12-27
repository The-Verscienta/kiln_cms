defmodule KilnCMS.CMS.SiteChallengeSettings do
  @moduledoc """
  A site's own human verification for its public forms (#2505): whether its
  forms may ask for a check at all, and the provider and keys they ask with,
  entered by the site's admin at `/editor/human-verification` instead of by the
  operator in `CHALLENGE_*`.

  Read through `KilnCMS.Challenge.SiteSettings`, which owns the precedence rule
  and the fail direction; nothing else should read this row. **Forms only**: an
  account signs in on every site it belongs to, so sign-in and registration
  stay the operator's (`docs/decisions/0020-*`).

  ## What a row says

    * `mode: :off` — no form on this site asks for a check, whatever each form
      is set to. Any keys are kept.
    * `mode: :inherit` with a provider — the site's own provider and keys.
    * `mode: :inherit` without one — the operator's, as with no row at all.

  Removing the row is the way back to the operator's keys.

  ## Who can write it, and what that means

  Org admin, like every `KilnCMS.CMS.OrgSettings` resource. On a hosted
  deployment that is a tenant, so:

    * **The operator's switch is a ceiling** (`Validations.ChallengeCeiling`,
      `docs/decisions/0018-*`): while they have the check off for forms, a site
      cannot set keys, but can still turn it off or remove them.
    * **The provider is a closed list** (`KilnCMS.Challenge.site_providers/0`):
      its script runs on the site's public pages. Kept as text, because a
      plugin's id is not known when this compiles.
    * **The secret is database-only.** It is encrypted into `secret_encrypted`
      (`KilnCMS.Keys.Vault`) and never read back into a form. There is no env-var
      or file source for it: a tenant who could name one could have the
      operator's own secrets sent to a provider.

  Reads are admin-only too, apart from the resolver's own.

  ## The secret on a save

  See `Changes.StoreChallengeSecret`: blank keeps the stored one, and changing
  the provider drops it. It is left out of the upsert's fields, so a second
  `:save` cannot blank it; what that leaves behind can never be another
  provider's secret in use, because each is encrypted with its provider's name.
  """
  use KilnCMS.CMS.OrgSettings,
    table: "site_challenge_settings",
    accept: [:mode, :provider, :site_key],
    save_arguments: [{:secret_key, :string, sensitive?: true}],
    save_changes: [KilnCMS.CMS.Changes.StoreChallengeSecret],
    read: :admin,
    system_actions: [read: :challenge]

  postgres do
    # Ash casts `mode` to an existing atom on read, so an out-of-band write of
    # another string could fail the read, and with it every form on the site.
    check_constraints do
      check_constraint :mode, "site_challenge_settings_mode_must_be_known",
        check: "mode IN ('inherit', 'off')"
    end
  end

  changes do
    change KilnCMS.CMS.Changes.BustSiteChallenge, on: [:create, :update, :destroy]
  end

  validations do
    validate KilnCMS.CMS.Validations.ChallengeCeiling

    # It goes into every page with a form, and into those pages' ETags.
    validate match(:site_key, ~r/\A[A-Za-z0-9._:\/+=@-]+\z/),
      message: "must be the key as the provider shows it, without spaces"
  end

  attributes do
    attribute :mode, :atom do
      default :inherit
      allow_nil? false
      public? true
      constraints one_of: [:inherit, :off]
    end

    attribute :provider, :string, public?: true, constraints: [max_length: 32]
    attribute :site_key, :string, public?: true, constraints: [max_length: 200]

    # Set only by `Changes.StoreChallengeSecret`, from the `:secret_key`
    # argument. `Vault.Ciphertext`, not plain `:binary`, so
    # `mix kiln.vault.reencrypt` walks it across a `SECRET_KEY_BASE` rotation
    # (#1487).
    attribute :secret_encrypted, KilnCMS.Keys.Vault.Ciphertext do
      sensitive? true
      writable? false
    end
  end
end
