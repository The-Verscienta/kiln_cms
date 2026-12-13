defmodule KilnCMS.Accounts.Changes.RecordServerResetOnSites do
  @moduledoc """
  Records a reset done on the server (#3844, `User.:reset_second_factor_from_server`)
  in the security log of **every site the account belongs to**: one
  `second_factor_reset` event each, with `via: "release"` and no actor,
  beside the one in the instance log.

  The console's reset is recorded in the site it is done from, which must be
  one the account belongs to (`Changes.ResetSecondFactor`). The server has
  no such site, so it records in each of the account's own: their admins
  hear of it (the event raises the site's `two_factor_disabled` alert) and no
  other site's admins, alert recipients or webhooks are told about an
  account that is not theirs. A legacy account with no membership belongs to
  the default site, as `KilnCMS.Security.AuthEvents.member_of/2` says.

  In the transaction, in an `after_action`: an event that cannot be written
  rolls the reset back. A skipped one (`KilnCMS.Security.Recorder` skips an
  event it has no tenant for) does not, as for `KilnCMS.Security.Changes.Record`.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.ResetSecondFactor
  alias KilnCMS.Security.Recorder

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.after_action(changeset, fn changeset, user ->
      metadata = changeset |> ResetSecondFactor.counts() |> Map.put("via", "release")

      with {:ok, org_ids} <- site_ids(user.id),
           do: record_all(org_ids, user, metadata, changeset)
    end)
  end

  defp record_all(org_ids, user, metadata, changeset) do
    Enum.reduce_while(org_ids, {:ok, user}, fn org_id, ok ->
      case record(user, org_id, metadata, changeset) do
        {:error, error} -> {:halt, {:error, error}}
        _recorded_or_skipped -> {:cont, ok}
      end
    end)
  end

  @doc """
  The sites whose security log records a server reset of `user_id`: those
  it is an active member of. A legacy account with no membership row at all
  belongs to the default site; a pending or rejected application is not a
  membership, so an account with only those is recorded in no site's log
  (the instance log still has it).
  """
  @spec site_ids(Ash.UUID.t()) :: {:ok, [Ash.UUID.t()]} | {:error, term()}
  def site_ids(user_id) do
    # authorize?: false — the same membership read `AuthEvents.member_of/2`
    # makes; only the site ids leave this function, to address the events.
    case Accounts.list_memberships_for_user(user_id, authorize?: false) do
      {:ok, []} -> {:ok, [Accounts.default_org_id()]}
      {:ok, memberships} -> {:ok, active_site_ids(memberships)}
      {:error, error} -> {:error, error}
    end
  end

  defp active_site_ids(memberships) do
    memberships
    |> Enum.filter(&(&1.status == :active))
    |> Enum.map(& &1.organization_id)
    |> Enum.uniq()
  end

  defp record(user, org_id, metadata, changeset) do
    Recorder.record(:second_factor_reset,
      scope: :site,
      tenant: org_id,
      user: nil,
      target_type: "user",
      target_id: user.id,
      metadata: metadata,
      request: changeset.context[Recorder.context_key()]
    )
  end
end
