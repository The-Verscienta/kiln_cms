defmodule KilnCMSWeb.Graphql.MembershipCheck do
  @moduledoc """
  Reads the caller's membership of the site before a GraphQL query or mutation
  on an Ash resource runs, and answers `temporarily_unavailable` when it cannot
  be read (`KilnCMS.Accounts.Scoping.LookupError`).

  The policy checks would raise the same error a moment later, but AshGraphql
  answers anything raised with `something_went_wrong`, which tells a client
  neither that nothing was written nor that it may try again. The answer is
  memoized (`KilnCMS.Accounts.Scoping`), so the checks after it cost no second
  read. It decides nothing: an anonymous caller, and one whose membership was
  read, go on to the policies.

  The error is a top-level one, for a mutation too.
  """
  @behaviour Absinthe.Middleware

  alias KilnCMS.Accounts.Scoping

  @impl Absinthe.Middleware
  def call(%{state: :unresolved, context: %{actor: %{} = actor, tenant: tenant}} = resolution, _)
      when not is_nil(tenant) do
    case Scoping.fetch_tier(actor, tenant) do
      {:ok, _tier} ->
        resolution

      {:error, error} ->
        Absinthe.Resolution.put_result(resolution, {:error, AshGraphql.Error.to_error(error)})
    end
  end

  def call(resolution, _opts), do: resolution
end
