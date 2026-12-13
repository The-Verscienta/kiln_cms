defmodule KilnCMS.Accounts.Checks.AdminOfMembershipOrg do
  @moduledoc """
  Matches an actor whose effective tier is `:admin` on the organization a
  membership belongs to (#2251) — the registration queue's and its decisions'
  check on `KilnCMS.Accounts.OrgMembership`.

  The org comes from the **row** (`organization_id` on the changeset's data) for
  `:approve_registration` and `:reject_registration`, and from the
  `organization_id` **argument** for the `:registration_queue` read. Never from
  the request's tenant: memberships are global, and the host a request arrives on
  is the client's choice, so an admin of site B asking from any host is still
  refused site A's rows.

  The tier is `KilnCMS.Accounts.Scoping.tier_source/2`, the one every other
  tier check asks. Anything else — no actor, a system actor, a query without
  the argument — does not match.

  ## Platform power, while the console shares an origin

  `tier_source/2` makes a platform admin `:admin` on every org, and here the
  org comes from the row, not the request: a script on org B's pages could
  decide org A's registrations, or read A's queue, with a visiting platform
  admin's session. So while `KilnCMS.Accounts.ConsoleOrigin.refuses?/1` holds
  for the action (every one of these: the decisions are writes outside its
  power-reducing list, the queue a read of personal data), the platform branch
  doesn't count and only an `:active` admin membership on that org does
  (`Scoping.membership_tier/2`; ADR 0093).

  ## `standing?: true`: deciding takes a standing admin

  `:approve_registration` and `:reject_registration` use the check with
  `standing?: true` (#2515), and then a temporary grant never counts:

    * a member matches only by an `:active` membership on the row's org whose
      **standing** `role` is `:admin` (`Scoping.standing_membership_tier/2`).
      A live `granted_role` on the membership (a "48-hour site admin") is
      refused;
    * the platform branch counts only for a **standing** platform admin
      (`User.role == :admin`), and still not while `ConsoleOrigin.refuses?/1`
      holds.

  It is the rule `KilnCMS.Accounts.Validations.StandingAdminOnly` makes for a
  temporary platform admin (who passes the resource's admin bypass and is
  refused there), applied to the site tier: a decision outlasts the grant that
  would have let a grantee make it. The queue read stays an effective admin's,
  as it is for a temporary platform admin.
  """
  use Ash.Policy.SimpleCheck

  alias KilnCMS.Accounts.ConsoleOrigin
  alias KilnCMS.Accounts.Scoping

  @impl Ash.Policy.Check
  def describe(opts) do
    if Keyword.get(opts, :standing?, false),
      do: "a standing admin of the membership's organization",
      else: "an admin of the membership's organization"
  end

  @impl Ash.Policy.SimpleCheck
  def match?(nil, _context, _opts), do: false

  def match?(actor, %{subject: subject} = context, opts) do
    case org_id(subject) do
      org_id when is_binary(org_id) ->
        if Keyword.get(opts, :standing?, false),
          do: standing_admin?(actor, org_id, context),
          else: admin?(actor, org_id, context)

      _none ->
        false
    end
  end

  def match?(_actor, _context, _opts), do: false

  defp admin?(actor, org_id, context) do
    case Scoping.tier_source(actor, org_id) do
      {:admin, :platform, _user} ->
        if ConsoleOrigin.refuses?(context),
          do: Scoping.membership_tier(actor, org_id) == :admin,
          else: true

      {tier, _source, _record} ->
        tier == :admin
    end
  end

  # A standing site admin, or a standing platform admin while the console's
  # origin allows platform power. The membership is asked first, so the
  # origin's organization count is paid only by a platform admin who is not
  # also a standing admin here.
  defp standing_admin?(actor, org_id, context) do
    Scoping.standing_membership_tier(actor, org_id) == :admin or
      (standing_platform_admin?(actor) and not ConsoleOrigin.refuses?(context))
  end

  defp standing_platform_admin?(%{anonymized_at: %DateTime{}}), do: false
  defp standing_platform_admin?(actor), do: Map.get(actor, :role) == :admin

  defp org_id(%Ash.Changeset{data: %{organization_id: org_id}}), do: org_id
  defp org_id(%Ash.Query{} = query), do: Ash.Query.get_argument(query, :organization_id)
  defp org_id(_subject), do: nil
end
