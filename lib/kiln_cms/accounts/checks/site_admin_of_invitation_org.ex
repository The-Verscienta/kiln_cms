defmodule KilnCMS.Accounts.Checks.SiteAdminOfInvitationOrg do
  @moduledoc """
  Matches a **site admin** inviting people to their own site (#2451): the
  `KilnCMS.Accounts.Invitation` check below the platform-admin bypass.

  All of these must hold:

    * **The action is one a site admin may take:** `:for_org`, `:invite`,
      `:resend`, `:revoke` or `:add_or_invite`. Any other action never
      matches, so a policy that lists this check cannot open the system-only
      ones (`:retire`, `:prune_expired`, …) by mistake.
    * **The org.** It comes from the **row** (`organization_id` on the
      changeset's data) for `:resend` and `:revoke`, the `organization_id`
      **attribute** for `:invite`, and the `organization_id` **argument** for
      `:for_org` and `:add_or_invite`.
    * **It is the request's own org.** The tenant the call carries (the org
      the request's host resolved, passed as `tenant:`) must be that same org.
      A call with no tenant never matches. So a site admin of A asking from
      B's host is refused A's invitations, and a script on B's pages driving
      a visiting admin's session reaches nothing on A (threat model,
      residual 16).
    * **A standing site admin.** The actor holds an `:active` membership on
      that org whose standing `role` is `:admin`
      (`KilnCMS.Accounts.Scoping.standing_membership_tier/2`). A live
      temporary grant to admin does not count: the invitation would outlast
      the grant, the rule `KilnCMS.Accounts.Validations.StandingAdminOnly`
      makes for temporary platform admins.
    * **Below admin, with no custom role.** The tier is `:editor` or
      `:viewer` and `role_id` is nil. For `:resend` both the row as it stands
      and the values the call would write are checked, so a site admin can
      neither resend an `:admin` invitation nor resend one up to `:admin`.
      `:admin` invitations stay platform-only (a site admin cannot otherwise
      make a site admin), and custom roles are a platform admin's to read and
      assign. The row here is the struct the caller passed, which may be
      stale, so `KilnCMS.Accounts.Changes.LockInvitationWithinCap` asks the
      same of the stored row again, locked, inside the transaction.

  A refusal is the policy's `Forbidden`, not a field error: the Registrations
  form offers only *Editor* and *Viewer*, so another value is a crafted
  payload, and a validation would explain the rules to an editor who was
  never going to be allowed near them.

  Not gated by `KilnCMS.Accounts.ConsoleOrigin`: that refusal is about
  platform-admin power, and this is a site admin acting on their own site
  from that site's own host, which a script on that site already has behind
  it. A platform admin who is also a standing admin of the request's site
  passes here while the refusal withholds their platform power.
  """
  use Ash.Policy.SimpleCheck

  alias KilnCMS.Accounts.Scoping

  @actions [:for_org, :invite, :resend, :revoke, :add_or_invite]
  @tiers [:editor, :viewer]

  @doc "The actions this check can match."
  @spec actions() :: [atom()]
  def actions, do: @actions

  @doc "Whether a tier and custom role are within a site admin's cap."
  @spec below_admin?(atom() | nil, Ecto.UUID.t() | nil) :: boolean()
  def below_admin?(role, role_id), do: allowed?(role, role_id)

  @impl Ash.Policy.Check
  def describe(_opts),
    do: "a standing admin of the invitation's site, on that site's own host, below admin tier"

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(%{} = actor, %{subject: subject, action: %{name: name}}, _opts)
      when name in @actions do
    org_id = org_id(subject)

    is_binary(org_id) and org_id == request_org_id(subject) and within_cap?(subject) and
      Scoping.standing_membership_tier(actor, org_id) == :admin
  end

  def match?(_actor, _context, _opts), do: false

  # The org the call acts on: the row's, the attribute's or the argument's.
  defp org_id(%Ash.Changeset{action_type: :create} = changeset),
    do: Ash.Changeset.get_attribute(changeset, :organization_id)

  defp org_id(%Ash.Changeset{data: %{organization_id: org_id}}), do: org_id
  defp org_id(%Ash.Query{} = query), do: Ash.Query.get_argument(query, :organization_id)

  defp org_id(%Ash.ActionInput{} = input),
    do: Ash.ActionInput.get_argument(input, :organization_id)

  defp org_id(_subject), do: nil

  defp request_org_id(%{tenant: tenant}), do: tenant_id(tenant)
  defp request_org_id(_subject), do: nil

  # Matched by key, not by struct, as `PlatformAdminOnRequestOrg` does.
  defp tenant_id(id) when is_binary(id), do: id
  defp tenant_id(%{id: id, slug: _slug}) when is_binary(id), do: id
  defp tenant_id(_tenant), do: nil

  # The tier and custom role the call would leave on the invitation, and for
  # a row that exists, the ones it holds now.
  defp within_cap?(%Ash.Query{}), do: true

  defp within_cap?(%Ash.ActionInput{} = input),
    do:
      allowed?(
        Ash.ActionInput.get_argument(input, :role) || :viewer,
        Ash.ActionInput.get_argument(input, :role_id)
      )

  defp within_cap?(%Ash.Changeset{action_type: :create} = changeset),
    do:
      allowed?(
        Ash.Changeset.get_attribute(changeset, :role),
        Ash.Changeset.get_attribute(changeset, :role_id)
      )

  defp within_cap?(%Ash.Changeset{data: data} = changeset) do
    allowed?(Map.get(data, :role), Map.get(data, :role_id)) and
      allowed?(
        Ash.Changeset.get_attribute(changeset, :role),
        Ash.Changeset.get_attribute(changeset, :role_id)
      )
  end

  defp within_cap?(_subject), do: false

  defp allowed?(role, nil) when role in @tiers, do: true
  defp allowed?(_role, _role_id), do: false
end
