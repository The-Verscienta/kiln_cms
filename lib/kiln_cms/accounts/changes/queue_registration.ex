defmodule KilnCMS.Accounts.Changes.QueueRegistration do
  @moduledoc """
  `:register_with_password` gives the new account its
  `KilnCMS.Accounts.OrgMembership` on the site it registered on, in the same
  transaction as the account (ADR 0118): `:pending` when that site requires
  approval (#2251), an active `:viewer` when it does not.

  The site is the registration's tenant — the host org, as `RegisterForm` and
  the password strategy pass it — and the default org when there is none. Only
  that site's setting is read: approval on the default org does not cover
  sign-ups on another site, whose accounts hold nothing on the default org.

  ## Two hooks

    * `before_transaction`: takes the site's setting as
      `Changes.RefuseClosedRegistration` read it earlier in the same action,
      or reads it (`KilnCMS.Accounts.RegistrationPolicy`) when that change is
      not declared, once, when the action runs —
      not in the change body, which `AshPhoenix.Form.validate/2` runs per
      keystroke — and before the transaction opens, so no connection is held
      for it. An unreadable setting refuses the registration
      (`RegistrationRefused`, `:settings_unavailable`) and nothing is created:
      **fail closed**, because "no approval needed" is the direction that lets
      an unreviewed account in.
    * `after_action`: creates the row through `OrgMembership.:queue_registration`
      or `:register_member` as `KilnCMS.SystemActor.new(:registrations)` — the
      one actor those actions admit. A failure there rolls the account back
      with it, so no account is ever left without its row.

  ## Only a new account is queued

  The row is written for the account this same action creates, at `:viewer`
  (`:register_with_password` refuses an address that already has an
  account). So no account that already holds a tier ever waits here, and
  approving a registration never lowers anyone (#3179).
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.RefuseClosedRegistration
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Security.Recorder

  @verdict_key :registration_approval_required

  @impl true
  def change(changeset, _opts, _context) do
    changeset
    |> Ash.Changeset.before_transaction(&read_setting/1)
    |> Ash.Changeset.after_action(&join/2)
  end

  defp read_setting(%{valid?: false} = changeset), do: changeset

  defp read_setting(changeset) do
    case approval_required(changeset) do
      {:ok, org_id, required?} ->
        Ash.Changeset.set_context(changeset, %{@verdict_key => {org_id, required?}})

      {:error, :unavailable} ->
        Ash.Changeset.add_error(
          changeset,
          RegistrationRefused.exception(field: :email, reason: :settings_unavailable)
        )
    end
  end

  defp approval_required(changeset) do
    case RefuseClosedRegistration.settings(changeset) do
      {org_id, settings} ->
        {:ok, org_id, settings.approval_required}

      nil ->
        org_id = Accounts.org_id(changeset.tenant)

        with {:ok, required?} <- RegistrationPolicy.approval_required(org_id),
             do: {:ok, org_id, required?}
    end
  end

  defp join(changeset, user) do
    {org_id, required?} = Map.fetch!(changeset.context, @verdict_key)
    attrs = %{organization_id: org_id, user_id: user.id, new_account?: true, method: :password}

    opts = [
      actor: KilnCMS.SystemActor.new(:registrations),
      context: Map.take(changeset.context, [Recorder.context_key()])
    ]

    result =
      if required?,
        do: Accounts.queue_registration(attrs, opts),
        else: Accounts.register_member(attrs, opts)

    with {:ok, _membership} <- result, do: {:ok, user}
  end
end
