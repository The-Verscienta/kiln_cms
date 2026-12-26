defmodule KilnCMS.Accounts.Preparations.LiveInvitationsForAddress do
  @moduledoc """
  The filter behind `Invitation.:live_for_address` (#2450): the invitations an
  address holds that have not expired, on the site named by `organization_id`
  when one is given, on every site otherwise. Revoked, retired and accepted
  invitations are gone, so they match nothing either. Nor does one whose tier
  this release does not know (#3508): single sign-on honours nothing for it.

  System-only. The action's policy forbids every authorized caller, and this
  refuses an actor-carrying call itself, as `Preparations.InvitationByToken`
  does for the token lookup.
  """
  use Ash.Resource.Preparation

  require Ash.Query

  alias KilnCMS.Accounts.RoleGrant

  @impl true
  def prepare(query, _opts, %{actor: actor}) when not is_nil(actor),
    do: Ash.Query.filter(query, false)

  def prepare(query, _opts, _context) do
    query = Ash.Query.filter(query, role in ^RoleGrant.tiers())

    case {Ash.Query.get_argument(query, :email), Ash.Query.get_argument(query, :organization_id)} do
      {nil, _org_id} ->
        Ash.Query.filter(query, false)

      {email, nil} ->
        Ash.Query.filter(query, email == ^email and expires_at > now())

      {email, org_id} ->
        Ash.Query.filter(
          query,
          email == ^email and organization_id == ^org_id and expires_at > now()
        )
    end
  end
end
