defmodule KilnCMS.CMS.Validations.RegistrationExpiryStandingAdmin do
  @moduledoc """
  Only a **standing** admin of the site may change
  `KilnCMS.CMS.SiteRegistration.expire_unconfirmed_after_days` (#2515).

  The setting makes `KilnCMS.Accounts.Registrations.ExpiryWorker` reject
  registrations every day, with no admin watching. Rejections outlast the
  grant that would have allowed them, which is why deciding a registration
  already takes a standing admin (`KilnCMS.Accounts.Validations.StandingAdminOnly`
  on `OrgMembership`); a temporary admin who could set this would decide every
  future unconfirmed registration on the site long after the grant lapsed. So
  an actor who is an admin of the site only by a temporary grant, on the
  account (a temporary platform admin) or on the membership (a temporary site
  admin), is refused when the value would change. Saving the site's other
  registration switches with the stored value unchanged passes.

  The stored value is read as `KilnCMS.Accounts.RegistrationPolicy.settings/1`
  reads it, and only for such an actor; when it cannot be read the write is
  refused, since whether it changes cannot be shown.

  Like `StandingAdminOnly`, it fires for exactly one kind of actor, an
  effective admin of the site who is not a standing one (`Registrations.standing_admin?/2`).
  Everyone else passes through to the policies, so a plain editor still gets
  the policy's `Forbidden`, and a call with no actor (a seed, a release task)
  passes.

  On `:save` (the upsert, whose changeset cannot see the stored row),
  `:update` and `:destroy` (which sets the value back to `nil`).
  """
  use Ash.Resource.Validation

  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.Scoping

  @field :expire_unconfirmed_after_days

  @impl true
  def validate(_changeset, _opts, %{actor: nil}), do: :ok

  def validate(changeset, _opts, %{actor: %{} = actor}) do
    org_id = Scoping.subject_org_id(changeset)

    if temporary_admin?(actor, org_id) and changes_value?(changeset, org_id) do
      {:error,
       field: @field,
       message:
         "can only be changed by a standing admin — a temporary admin cannot turn " <>
           "registrations away automatically"}
    else
      :ok
    end
  end

  def validate(_changeset, _opts, _context), do: :ok

  defp temporary_admin?(actor, org_id),
    do:
      Scoping.effective_tier(actor, org_id) == :admin and
        not Registrations.standing_admin?(actor, org_id)

  defp changes_value?(changeset, org_id) do
    case RegistrationPolicy.settings(org_id) do
      {:ok, %{@field => stored}} -> new_value(changeset) != stored
      {:error, :unavailable} -> true
    end
  end

  defp new_value(%Ash.Changeset{action_type: :destroy}), do: nil
  defp new_value(changeset), do: Ash.Changeset.get_attribute(changeset, @field)
end
