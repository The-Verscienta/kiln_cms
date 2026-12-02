defmodule KilnCMS.Accounts.Checks.PlatformAdminOnRequestOrg do
  @moduledoc """
  A platform admin's read of `OrgMembership` and `Invitation` rows on the
  **request's own organization**: the tenant the request's host resolved, set
  on the query (`tenant:`), never an argument or a row (ADR 0093).

  While the console shares an origin, `KilnCMS.Accounts.Checks.PlatformAdmin`
  no longer admits these reads (`KilnCMS.Accounts.ConsoleOrigin.personal_data/0`).
  This check gives back the one slice that costs nothing: the rows of the org
  whose site the request came from. That org's admin is the party whose
  injected code the refusal guards against, and already manages those people,
  so a script there learns nothing new from them. With them readable, the Team
  page can still remove a member, revoke an invitation and end a temporary
  tier, the carve-outs `ConsoleOrigin.power_reducing/0` keeps.

  A filter: `organization_id == <request org>`. Another org's rows, and a query
  with no tenant, read as none. An actor who isn't an effective platform admin
  gets nothing from it; when the refusal is off, `PlatformAdmin`'s bypass
  already admitted every row.
  """
  use Ash.Policy.FilterCheck

  require Ash.Expr

  alias KilnCMS.Accounts.RoleGrant

  @impl true
  def describe(_opts), do: "a platform admin, on the request's own organization"

  @impl true
  def filter(actor, authorizer, _opts) do
    case {platform_admin?(actor), tenant_org_id(authorizer)} do
      {true, org_id} when is_binary(org_id) -> Ash.Expr.expr(organization_id == ^org_id)
      _other -> false
    end
  end

  defp platform_admin?(%{anonymized_at: %DateTime{}}), do: false
  defp platform_admin?(%{} = actor), do: RoleGrant.effective_role(actor) == :admin
  defp platform_admin?(_actor), do: false

  defp tenant_org_id(%{query: %Ash.Query{tenant: tenant}}), do: org_id(tenant)
  defp tenant_org_id(%{subject: %Ash.Query{tenant: tenant}}), do: org_id(tenant)
  defp tenant_org_id(_authorizer), do: nil

  # Matched by key, not by struct: a policy check that pattern-matches a
  # resource struct makes the resource depend on itself at compile time.
  defp org_id(id) when is_binary(id), do: id
  defp org_id(%{id: id, slug: _slug}) when is_binary(id), do: id
  defp org_id(_tenant), do: nil
end
