defmodule KilnCMS.CMS.Validations.WebhookEndpointInRequestOrg do
  @moduledoc """
  Refuses a write to a webhook endpoint that is not in the request's org
  (#2385): `:update`, `:destroy` and `:rotate_secret`.

  The admin check (`KilnCMS.CMS.Checks.OrgAdmin`) judges the org the request
  is in: the changeset's tenant, else the default org
  (`KilnCMS.Accounts.Scoping.subject_org_id/1`). It never looks at the
  endpoint's own `org_id`. Ash takes a changeset's tenant from the caller's
  `tenant:` or, failing that, from the record's read metadata, so a write is
  only truly tenant-less when the record was itself read without one.

  In a strict-tenancy build (the default, and every release) that cannot
  happen: a tenant-less read is refused, and a tenanted write is filtered to
  its tenant. In a fail-open build (`config :kiln_cms, :strict_tenancy,
  false`, and the main test suite) a tenant-less read returns every org's
  endpoints, and without this check an admin of the default org could then
  re-point, delete or rotate another org's endpoint. Here the two orgs must
  agree, so the write is judged against the endpoint the admin check judged.

  It also runs when a tenant is set, and then agrees with Ash's own scoping
  (the write is already filtered to the tenant): keep it on every write
  action, tenanted callers included.
  Reads are not covered: in a fail-open build a tenant-less read of any
  `OrgAdmin` resource crosses orgs, which is a property of that build.
  """
  use Ash.Resource.Validation

  alias Ash.Error.Changes.InvalidChanges
  alias KilnCMS.Accounts.Scoping

  @impl true
  def validate(changeset, _opts, _context) do
    case changeset.data do
      %{org_id: org_id} when is_binary(org_id) ->
        if org_id == Scoping.subject_org_id(changeset) do
          :ok
        else
          # Names neither org: the caller is not entitled to learn where the
          # endpoint lives.
          {:error, InvalidChanges.exception(message: "is not a webhook endpoint of this site")}
        end

      # A create has no stored row to compare (Ash stamps `org_id` from the
      # tenant), so there is nothing to judge.
      _new ->
        :ok
    end
  end
end
