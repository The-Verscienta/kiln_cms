defmodule KilnCMS.Accounts.RestoreHoldCoverageTest do
  @moduledoc """
  Keeps `scripts/restore.sh`'s staff rule in step with the account resources.

  `restore.sh` holds every staff account after a restore with fixed SQL of its
  own, so it repeats who has access: the tier on the user or a membership, a
  live temporary grant, and read audiences no billing tier claims. Every
  attribute of `User`, `OrgMembership`, `Role` and `Billing.MembershipTier` is
  classified here. One that grants access, or that the hold reads, must be in
  the script's account inventory (`acct_field <table>.<column>`); a new
  attribute fails this test until someone classifies it, and so decides
  whether the script has to learn about it.

  The hold lives in `users.hashed_password`, so it relies on no migration
  after the one that created the column ever writing it (a migration that
  did would lift or rewrite holds in a restored database). That is pinned
  here too.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Passkey
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.Role
  alias KilnCMS.Accounts.User
  alias KilnCMS.Accounts.UserIdentity
  alias KilnCMS.Billing.MembershipTier

  @script Path.expand("../../../scripts/restore.sh", __DIR__)
  @migrations Path.expand("../../../priv/repo/migrations", __DIR__)
  @hashed_password_migration "20260621222539"

  # :grants_access — gives a tier or read access, so the staff rule reads it.
  # :read_by_hold — not access itself, but the hold reads it (who an account
  #   is, whether it is erased or held, which membership, a claim that takes
  #   an audience out of the rule).
  # :no_access — grants nothing: it narrows a tier (scopes, field grants,
  #   custom roles), or has nothing to do with access.
  # :kept_on_purpose — a credential the hold deliberately leaves in place,
  #   because the app refuses it while the account is held.
  @classes %{
    User => %{
      id: :read_by_hold,
      email: :read_by_hold,
      hashed_password: :read_by_hold,
      anonymized_at: :read_by_hold,
      role: :grants_access,
      granted_role: :grants_access,
      granted_role_expires_at: :grants_access,
      audiences: :grants_access,
      name: :no_access,
      confirmed_at: :no_access,
      editable_types: :no_access,
      readable_types: :no_access,
      field_grants: :no_access,
      field_read_grants: :no_access,
      notify_on_review_request: :no_access,
      notify_on_publish: :no_access,
      notify_on_return_to_draft: :no_access,
      notify_on_comment: :no_access,
      notify_on_registration: :no_access,
      notify_on_security_alert: :no_access,
      notify_on_webhook_failure: :no_access,
      notify_on_backup: :no_access,
      nav_preset: :no_access,
      status_marks: :no_access,
      content_list_columns: :no_access,
      # Second factors are kept on purpose: a held account keeps them.
      totp_secret: :no_access,
      legacy_totp_secret: :no_access,
      totp_confirmed_at: :no_access,
      totp_pending_secret: :no_access,
      legacy_totp_pending_secret: :no_access,
      totp_recovery_hashes: :no_access,
      inserted_at: :no_access
    },
    OrgMembership => %{
      user_id: :read_by_hold,
      status: :read_by_hold,
      role: :grants_access,
      granted_role: :grants_access,
      granted_role_expires_at: :grants_access,
      audiences: :grants_access,
      id: :no_access,
      # Billing claims count in any org (Billing.Entitlements), so the org
      # does not enter the rule.
      organization_id: :no_access,
      editable_types: :no_access,
      readable_types: :no_access,
      field_grants: :no_access,
      field_read_grants: :no_access,
      # A custom role only narrows the membership's tier.
      role_id: :no_access,
      decided_at: :no_access,
      # Marks a rejection the expiry made (#2515); grants nothing.
      expired_at: :no_access,
      created_account: :no_access,
      # Lets a site admin's invitation raise the row; grants nothing itself.
      self_registered: :no_access,
      inserted_at: :no_access,
      updated_at: :no_access
    },
    Role => %{
      id: :no_access,
      org_id: :no_access,
      name: :no_access,
      description: :no_access,
      editable_types: :no_access,
      readable_types: :no_access,
      field_grants: :no_access,
      field_read_grants: :no_access,
      inserted_at: :no_access,
      updated_at: :no_access
    },
    # The hold deletes a held account's passkeys: it reads which user each
    # belongs to.
    Passkey => %{
      user_id: :read_by_hold,
      id: :no_access,
      name: :no_access,
      credential_id: :no_access,
      public_key: :no_access,
      sign_count: :no_access,
      last_used_at: :no_access,
      inserted_at: :no_access,
      updated_at: :no_access
    },
    # SSO links are kept on purpose: the app refuses SSO for a held account,
    # and the link works again once the account is approved.
    UserIdentity => %{
      id: :kept_on_purpose,
      user_id: :kept_on_purpose,
      uid: :kept_on_purpose,
      strategy: :kept_on_purpose,
      access_token: :kept_on_purpose,
      access_token_expires_at: :kept_on_purpose,
      refresh_token: :kept_on_purpose
    },
    MembershipTier => %{
      audience: :read_by_hold,
      id: :no_access,
      # Any tier in any org claims its audience, active or not.
      org_id: :no_access,
      active: :no_access,
      name: :no_access,
      slug: :no_access,
      description: :no_access,
      provider_price_id: :no_access,
      price_config: :no_access,
      position: :no_access,
      inserted_at: :no_access,
      updated_at: :no_access
    }
  }

  test "every attribute of the account resources is classified" do
    for {resource, classes} <- @classes do
      names = resource |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name) |> Enum.sort()

      assert names == classes |> Map.keys() |> Enum.sort(),
             "#{inspect(resource)}: classify every attribute in #{__MODULE__} " <>
               "(new: #{inspect(names -- Map.keys(classes))}, " <>
               "gone: #{inspect(Map.keys(classes) -- names)}). One that grants access " <>
               "must be added to scripts/restore.sh's staff rule as well."
    end
  end

  test "every column the staff rule needs is in restore.sh's account inventory" do
    script = File.read!(@script)

    for {resource, classes} <- @classes,
        {name, class} <- classes,
        class in [:grants_access, :read_by_hold] do
      table = AshPostgres.DataLayer.Info.table(resource)
      column = resource |> Ash.Resource.Info.attribute(name) |> Map.fetch!(:source)

      assert script =~ ~r/^acct_field #{table}\.#{column} /m,
             "#{inspect(resource)}.#{name} (#{table}.#{column}) is #{class} " <>
               "but scripts/restore.sh does not read it"
    end
  end

  # The staff rule itself: the functions that assemble the SQL. A column in
  # the inventory but not in the rule would be read and then ignored.
  @rule_functions ~w(build_account_sql sql_staff_tier sql_unclaimed_audience)
  @aliases %{"users" => "u", "org_memberships" => "m"}

  test "every column that grants access is used by restore.sh's staff rule" do
    script = File.read!(@script)

    bodies =
      Map.new(@rule_functions, fn name ->
        [_, body] = Regex.run(~r/^#{name}\(\) \{\n(.*?)\n\}\n/ms, script)
        {name, body}
      end)

    rule = bodies |> Map.values() |> Enum.join("\n")

    for {resource, classes} <- @classes,
        {name, :grants_access} <- classes do
      table = AshPostgres.DataLayer.Info.table(resource)
      column = resource |> Ash.Resource.Info.attribute(name) |> Map.fetch!(:source)
      alias_ = Map.fetch!(@aliases, table)

      # Either named on the row's alias, or through sql_staff_tier's `$2`
      # with the builder calling it for that alias.
      direct? = rule =~ ~r/\b#{alias_}\.#{column}\b/
      tiered? = bodies["sql_staff_tier"] =~ ~r/\$2\.#{column}\b/

      called? =
        bodies["build_account_sql"] =~ ~r/^\s*sql_staff_tier \w+ #{alias_} /m

      assert direct? or (tiered? and called?),
             "#{inspect(resource)}.#{name} (#{table}.#{column}) grants access, but " <>
               "scripts/restore.sh's staff rule (#{Enum.join(@rule_functions, ", ")}) never reads it"
    end
  end

  test "restore.sh leaves SSO links alone" do
    for {resource, classes} <- @classes, Enum.any?(classes, &match?({_, :kept_on_purpose}, &1)) do
      table = AshPostgres.DataLayer.Info.table(resource)
      refute File.read!(@script) =~ table, "#{table} is kept on purpose"
    end
  end

  test "the sentinel prefix in restore.sh is the one the app reads" do
    prefix = RestoreHold.prefix()
    assert File.read!(@script) =~ "\nHOLD_PREFIX='#{prefix}'\n"

    # The stamp restore.sh writes is one the app parses back, and the whole
    # sentinel never passes for bcrypt nor is longer than bcrypt reads.
    sentinel = prefix <> "20261205T120000Z"
    assert RestoreHold.held?(sentinel)
    assert RestoreHold.held_since(sentinel) == ~U[2026-12-05 12:00:00Z]
    assert byte_size(sentinel) <= RestoreHold.max_bytes()
    refute String.starts_with?(prefix, "$")
  end

  test "no migration after the one that created users.hashed_password touches it" do
    later =
      @migrations
      |> File.ls!()
      |> Enum.filter(&(binary_part(&1, 0, 14) > @hashed_password_migration))

    assert later != []

    for file <- later do
      refute @migrations |> Path.join(file) |> File.read!() =~ "hashed_password",
             "#{file} mentions hashed_password: a migration that writes it would lift or " <>
               "rewrite the holds scripts/restore.sh leaves in a restored database"
    end
  end
end
