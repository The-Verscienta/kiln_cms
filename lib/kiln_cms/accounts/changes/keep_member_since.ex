defmodule KilnCMS.Accounts.Changes.KeepMemberSince do
  @moduledoc """
  Starts a new `KilnCMS.Accounts.OrgMembership` at the moment the context
  names (`context_key/0`) instead of now.

  For a row that replaces the legacy tier an account with no memberships
  already held on the default site: `LegacyAffiliation.ensure_default_membership/2`
  and `SiteSso.Admission` (ADR 0118). The account has been on that site since it
  was created, and a site's second-factor grace period
  (`KilnCMS.Accounts.TwoFactorRequirement.deadline/3`) counts from the
  membership's `inserted_at`, so a row dated now would hand a fresh grace period
  to someone past theirs.

  The context is set by those callers only; no API passes one.
  """
  use Ash.Resource.Change

  @key :kiln_member_since

  @doc "The Ash context key holding the `DateTime` the membership starts at."
  @spec context_key() :: atom()
  def context_key, do: @key

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      case changeset.context[@key] do
        %DateTime{} = since ->
          Ash.Changeset.force_change_attribute(changeset, :inserted_at, since)

        _none ->
          changeset
      end
    end)
  end
end
