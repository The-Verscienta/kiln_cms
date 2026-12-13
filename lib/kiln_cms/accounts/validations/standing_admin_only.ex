defmodule KilnCMS.Accounts.Validations.StandingAdminOnly do
  @moduledoc """
  Refuses a tier-granting write from an actor who is an admin only *temporarily*.

  A temporary admin grant (`KilnCMS.Accounts.RoleGrant`) is meant to be bounded.
  But everything it authorizes is decided by the actor's *effective* role, and the
  actions that grant tiers are among those things — so without this, a grantee
  could write `role: :admin` onto their own account, or grant themselves another
  thirty days, and the bound would last exactly as long as they chose. The design
  exists to avoid "a 48-hour admin is an admin forever"; this is the rule that
  makes it true.

  Declared on the actions that confer or extend a tier:
  `KilnCMS.Accounts.User`'s `:manage_access` and `:grant_temporary_role`, and
  every create/update on `KilnCMS.Accounts.OrgMembership` (a temporary platform
  admin making themselves a site admin would keep that tier after the platform
  grant lapsed). Ordinary admin work a grantee was trusted with — resetting a
  password, signing someone out, removing an account — is untouched.

  ## `message:` and `field:`

  The refusal says "can only be granted by a standing admin", which fits the
  actions that confer a tier. An action that confers none passes its own
  `message:` (and the `field:` it is about, `:role` by default) (#3844):
  `User.:reset_second_factor` and `User.:approve_restore_hold` name what a
  temporary admin may not do there.

  A validation rather than a policy check, for the reason
  `KilnCMS.Accounts.Validations.NotLastAdmin` gives: both resources open with an
  admin *bypass*, and a bypass that passes short-circuits every policy after it,
  so a `forbid_if` here would never run for exactly the actor it is aimed at.

  A call with no actor is a system call (`KilnCMS.Billing.Entitlements`, the
  release console, a seed) and passes: the rule is about who is *acting*, and a
  system call is not a grantee.

  ## Only the grantee

  It fires for exactly one kind of actor: an **effective** admin who is not a
  **standing** one. Everyone else passes through to the policies. A validation
  runs while the changeset is built — before authorization — so refusing a plain
  editor here would turn the policy's `Forbidden` into an `Invalid` that explains
  the grant rules to someone who was never going to be allowed near them.

  ## `site_admin_passes?: true`

  On `OrgMembership`'s `:approve_registration` and `:reject_registration`
  (#2515). Deciding a registration confers a tier only on the row's site, and
  its standing admins may decide it anyway, so a temporary platform admin who
  is also a **standing** admin of that site
  (`KilnCMS.Accounts.Scoping.standing_membership_tier/2`) passes: the grant adds
  nothing they did not already hold there. A temporary platform admin with no
  such membership is still refused here, because the resource's admin bypass
  admits them before the `standing?: true` policy is asked.
  """
  use Ash.Resource.Validation

  alias KilnCMS.Accounts.RoleGrant
  alias KilnCMS.Accounts.Scoping

  @default_message "can only be granted by a standing admin — a temporary admin cannot grant or extend a tier"

  @impl true
  def init(opts) do
    cond do
      not is_binary(Keyword.get(opts, :message, @default_message)) ->
        {:error, "message: must be a string"}

      not is_atom(Keyword.get(opts, :field, :role)) ->
        {:error, "field: must be an atom"}

      true ->
        {:ok, opts}
    end
  end

  @impl true
  def validate(_changeset, _opts, %{actor: nil}), do: :ok

  def validate(changeset, opts, %{actor: actor}) do
    grantee? =
      RoleGrant.effective_role(actor) == :admin and Map.get(actor, :role) != :admin and
        not standing_site_admin?(changeset, opts, actor)

    if grantee? do
      {:error,
       field: Keyword.get(opts, :field, :role),
       message: Keyword.get(opts, :message, @default_message)}
    else
      :ok
    end
  end

  def validate(_changeset, _opts, _context), do: :ok

  defp standing_site_admin?(%Ash.Changeset{data: %{organization_id: org_id}}, opts, actor)
       when is_binary(org_id) do
    Keyword.get(opts, :site_admin_passes?, false) and
      Scoping.standing_membership_tier(actor, org_id) == :admin
  end

  defp standing_site_admin?(_changeset, _opts, _actor), do: false
end
