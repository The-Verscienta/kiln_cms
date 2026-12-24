defmodule KilnCMS.Accounts.Changes.RefuseClosedRegistration do
  @moduledoc """
  Refuses `:register_with_password` on a site that closed registration
  (`KilnCMS.CMS.SiteRegistration` `registration_closed`).

  The site is the registration's tenant, as in `Changes.QueueRegistration`:
  the host org, and the default org when there is none.

  ## Before anything else happens

  Declared right after the per-address throttle and above every other change
  of the action, in a `before_transaction` hook. Those hooks run in the order
  they were added and stop at the first error, and no `before_action` runs on
  an invalid changeset. So on a closed site no human-verification token is
  spent, no password is sent to the breach lookup or hashed, and the address
  is never looked up: an address that has an account and one that has none
  get the same answer, and nobody is mailed.

  Not in the change body: `AshPhoenix.Form.validate/2` runs that per
  keystroke, and this reads a row.

  ## Failing closed

  An unreadable setting refuses the registration (`RegistrationRefused`,
  `:settings_unavailable`), as it does for the approval switch: "open" is the
  direction a site that closed registration meant to prevent.

  The settings read here are left in the changeset's context for
  `Changes.QueueRegistration` (`settings/1`), so a registration reads the row
  once.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.RegistrationPolicy

  @settings_key :registration_site_settings

  @doc """
  The `{org_id, settings}` this change read for `changeset`'s registration, or
  `nil` when it did not run or refused.
  """
  @spec settings(Ash.Changeset.t()) ::
          {Ash.UUID.t() | nil, RegistrationPolicy.settings()} | nil
  def settings(changeset), do: changeset.context[@settings_key]

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_transaction(changeset, &refuse_closed/1)
  end

  defp refuse_closed(%{valid?: false} = changeset), do: changeset

  defp refuse_closed(changeset) do
    org_id = Accounts.org_id(changeset.tenant)

    case RegistrationPolicy.settings(org_id) do
      {:ok, %{registration_closed: true}} ->
        refuse(changeset, :closed)

      {:ok, settings} ->
        Ash.Changeset.set_context(changeset, %{@settings_key => {org_id, settings}})

      {:error, :unavailable} ->
        refuse(changeset, :settings_unavailable)
    end
  end

  defp refuse(changeset, reason) do
    Ash.Changeset.add_error(
      changeset,
      RegistrationRefused.exception(field: :email, reason: reason)
    )
  end
end
