defmodule KilnCMS.Accounts.Changes.RefuseClosedConfirmation do
  @moduledoc """
  Refuses to confirm an account that registered on a site which has since
  closed registration (`KilnCMS.CMS.SiteRegistration` `registration_closed`).

  Closing registration stops new sign-ups. An account that signed up the day
  before and never confirmed its address is still a registration in
  progress, and letting it finish would let in exactly the person the site
  closed against. So the self-service ways an unconfirmed account becomes a
  confirmed one are refused while its site is closed:

    * `:confirm_new_user`, the emailed confirmation link;
    * `:reset_password_with_token`, a reset finished on an unconfirmed
      account, which confirms it;
    * `:take_over_by_magic_link`, a magic link followed to one. The sign-in
      fails with it (`Preparations.ClaimUnconfirmedAccount`), so the link
      signs nobody in to the unconfirmed account either.

  A confirmed account is never touched: the change attaches nothing unless
  the row was unconfirmed.

  Two doors stay open, on purpose:

    * `:accept_invitation_with_password`: an invitation is how accounts
      arrive on a closed site, and it is an admin's decision about this
      address;
    * `:take_over_by_sso`: the operator's own provider signs in to the whole
      installation and is not a site's to close, as with the deployment's
      own invite-only mode.

  A site's own single sign-on already refuses every unconfirmed account
  (`SiteSso.Admission`, rule 4).

  ## Which site

  The account's, not the request's: the confirmation link works on any host
  of the installation, so the host it is followed on decides nothing. The
  sites are those where the account holds a membership its own sign-up wrote
  and no admin has let in since: an active row still `self_registered` (ADR
  0118), or the `created_account` row of a registration that still waits or
  was turned away. Any one of them closed refuses. A row an admin wrote,
  approved or changed is that admin's decision about the person, so its
  site's closure does not reach them. An
  account with no memberships at all signed up before sign-ups wrote one, and
  holds its tier on the default site, so the default site's setting decides
  for it.

  ## When, and failing closed

  In a `before_transaction` hook: the settings are read before the
  transaction opens, so no connection is held for them and a failed read
  cannot abort the write's transaction. The token (and, for the confirmation
  link, the password) has been checked by then, so only the holder of a valid
  link is told the site is closed. An unreadable membership list or setting
  refuses with `:settings_unavailable`, which is worth retrying: the link is
  not used up.

  Declared on each action rather than resource-wide, and with no `atomic/3`:
  the three actions are not atomic, and a resource-wide change would be asked
  for an atomic form by every other `User` update.

  `field:` names the field the refusal is reported on (default `:id`).
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.RegistrationPolicy

  @impl true
  def init(opts) do
    if is_atom(Keyword.get(opts, :field, :id)),
      do: {:ok, opts},
      else: {:error, "field: must be the field the refusal is reported on"}
  end

  @impl true
  def change(%{data: %{confirmed_at: nil, id: user_id}} = changeset, opts, _context)
      when is_binary(user_id) do
    field = Keyword.get(opts, :field, :id)

    Ash.Changeset.before_transaction(changeset, fn
      %{valid?: false} = changeset ->
        changeset

      changeset ->
        case verdict(user_id) do
          :open -> changeset
          reason -> refuse(changeset, field, reason)
        end
    end)
  end

  def change(changeset, _opts, _context), do: changeset

  @doc """
  Whether the unconfirmed account `user_id` may still confirm: `:open`,
  `:closed` when a site it registered on has closed registration, or
  `:settings_unavailable` when that could not be read.
  """
  @spec verdict(Ash.UUID.t()) :: :open | :closed | :settings_unavailable
  def verdict(user_id) do
    # authorize?: false — a pre-auth read of the rows of the account being
    # confirmed; the emailed token is the credential and there is no actor
    # yet. Only decides: nothing read is returned.
    case Accounts.list_memberships_for_user(user_id, authorize?: false) do
      {:ok, memberships} -> memberships |> registered_on() |> Enum.reduce_while(:open, &site/2)
      {:error, _error} -> :settings_unavailable
    end
  end

  defp registered_on([]), do: [Accounts.default_org_id()]

  defp registered_on(memberships) do
    Enum.uniq(for m <- memberships, sign_up?(m), do: m.organization_id)
  end

  # The account's own sign-up, with no admin's decision to let it in since:
  # an active row nobody has touched (`self_registered`), or the row of the
  # registration that created the account while it waits or was turned away.
  defp sign_up?(%{self_registered: true}), do: true
  defp sign_up?(%{created_account: true, status: status}), do: status != :active
  defp sign_up?(_membership), do: false

  defp site(org_id, _open) do
    case RegistrationPolicy.closed(org_id) do
      {:ok, false} -> {:cont, :open}
      {:ok, true} -> {:halt, :closed}
      {:error, :unavailable} -> {:halt, :settings_unavailable}
    end
  end

  defp refuse(changeset, field, reason) do
    Ash.Changeset.add_error(
      changeset,
      RegistrationRefused.exception(field: field, reason: reason)
    )
  end
end
