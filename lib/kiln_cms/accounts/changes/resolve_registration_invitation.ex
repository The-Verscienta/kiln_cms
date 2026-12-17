defmodule KilnCMS.Accounts.Changes.ResolveRegistrationInvitation do
  @moduledoc """
  What `OrgMembership.:approve_registration_by_invitation` approves on
  (#2515): the invitation it names, read from the database, never facts the
  caller passes in.

  With an `invitation_id`, the invitation is read and must invite the
  registration's own applicant (its address, compared case-insensitively) to
  the registration's own site, at the `role` and `role_id` the caller
  passes: the approval is then `via: :invitation`, and the invitation was
  sent when the row says (`last_sent_at`, else `inserted_at`). Without one,
  it is a platform admin's direct add (`Invitations.AddOrInvite`): `via:
  :added`, decided now, and allowed only to a person (the action's policy
  admits a person only as a standing platform admin): the invitations
  system actor always names the invitation it honours. Anything else is
  refused (`:invitation_mismatch`) before anything is written.

  The facts go on the changeset's context under `context_key/0`, where
  `Changes.DecideRegistration` (the rejection comparison) and
  `KilnCMS.Security.Changes.RecordRegistration` (the event's `via`) read
  them. Before this, `via` and `invited_at` were arguments a standing
  platform admin calling the action from code could set to anything, so the
  audit event could say an invitation approved a row nobody invited.

  In a `before_action` hook, so the read happens inside the transaction, and
  declared before `DecideRegistration`, whose own hook reads the result. The
  invitation is read `authorize?: false`: the action's own policy has already
  admitted the actor, and the read only resolves the row they named.
  """
  use Ash.Resource.Change

  require Ash.Query

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.RegistrationRefused

  @context_key :registration_invitation

  @doc "The changeset context key the resolved facts are under."
  @spec context_key() :: atom()
  def context_key, do: @context_key

  @doc """
  The resolved facts on `changeset`: `%{via: :invitation | :added,
  invited_at: DateTime.t()}`, or `nil` before the hook has run.
  """
  @spec facts(Ash.Changeset.t()) :: %{via: :invitation | :added, invited_at: DateTime.t()} | nil
  def facts(%Ash.Changeset{context: context}), do: Map.get(context, @context_key)

  @impl true
  def change(changeset, _opts, context) do
    Ash.Changeset.before_action(changeset, &resolve(&1, context.actor))
  end

  defp resolve(changeset, actor) do
    case Ash.Changeset.get_argument(changeset, :invitation_id) do
      nil ->
        if match?(%Accounts.User{}, actor),
          do: put_facts(changeset, %{via: :added, invited_at: DateTime.utc_now()}),
          else: mismatch(changeset)

      invitation_id ->
        invitation = invitation(invitation_id)

        if honours?(invitation, changeset),
          do:
            put_facts(changeset, %{
              via: :invitation,
              invited_at: invitation.last_sent_at || invitation.inserted_at
            }),
          else: mismatch(changeset)
    end
  end

  # The registration's own site, applicant and tier: an invitation to someone
  # else, or at another tier, says nothing about this row.
  defp honours?(nil, _changeset), do: false

  defp honours?(invitation, %{data: row} = changeset) do
    invitation.organization_id == row.organization_id and
      invitation.role == Ash.Changeset.get_argument(changeset, :role) and
      invitation.role_id == Ash.Changeset.get_argument(changeset, :role_id) and
      same_address?(invitation.email, applicant_email(row.user_id))
  end

  defp same_address?(_invited, nil), do: false

  defp same_address?(invited, applicant),
    do: String.downcase(to_string(invited)) == String.downcase(to_string(applicant))

  defp applicant_email(user_id) do
    # authorize?: false — the applicant's address, compared and dropped
    case Accounts.get_user(user_id, authorize?: false, not_found_error?: false) do
      {:ok, %{email: email}} -> email
      _none -> nil
    end
  end

  defp mismatch(changeset),
    do:
      Ash.Changeset.add_error(
        changeset,
        RegistrationRefused.exception(field: :invitation_id, reason: :invitation_mismatch)
      )

  defp put_facts(changeset, facts),
    do: Ash.Changeset.set_context(changeset, %{@context_key => facts})

  defp invitation(invitation_id) do
    # authorize?: false — resolves the one invitation the admitted caller named;
    # it is only compared with the row, and nothing of it is returned
    case Accounts.list_invitations(
           authorize?: false,
           query:
             Accounts.Invitation
             |> Ash.Query.filter(id == ^invitation_id)
             |> Ash.Query.select([
               :id,
               :organization_id,
               :email,
               :role,
               :role_id,
               :last_sent_at,
               :inserted_at
             ])
         ) do
      {:ok, [invitation]} -> invitation
      _none -> nil
    end
  end
end
