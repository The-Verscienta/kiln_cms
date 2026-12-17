defmodule KilnCMS.Accounts.Changes.SendInvitation do
  @moduledoc """
  Mails an invitation (#2135) on `:invite` and `:resend`, and refuses by name
  when it would not arrive.

  Three refusals the admin is told about, all before anything is written:

    * the address is on a suppression list (`KilnCMS.Mail.suppressed?/2`, the
      instance-wide list and the site's own): `enqueue!/2` would drop the mail
      silently, and "Invitation sent." would be untrue. A platform admin is
      told why (`:suppressed`). Anyone else, a site admin inviting to their
      own site (#2451), is told only that no invitation could be sent
      (`:undeliverable`): the instance-wide list holds other sites' bounces
      and complaints;
    * the sender's invitation budget is spent
      (`KilnCMS.Accounts.AccountThrottle.allow_invitation_from?/1`, #2451):
      the number of invitations one person may send in the mail window,
      whatever the addresses;
    * the address's invitation budget is spent. An admin can name any address,
      and it is the mail that costs the recipient, so it is bounded like the
      reset and magic-link mail. Which budget depends on who sends, so one
      site's invitations never spend another's, or the operator's:
      * a platform admin spends the operator's share
        (`KilnCMS.Accounts.AccountThrottle.allow_mail?/2`, purpose
        `:invitation`) and is told by name (`:mail_budget`), as
        `KilnCMS.Accounts.AdminPasswordReset` reports a spent reset budget;
      * anyone else, a site admin, spends the site's own share of the address
        and then the ceiling across all sites
        (`KilnCMS.Accounts.AccountThrottle.allow_site_invitation?/2`). A spent
        share is the site's own sending, so it is told by name
        (`:mail_budget`). A spent ceiling is other sites' sending, so it is
        told only `:undeliverable`, like a suppressed address.

  A send refused by the policies never gets here, so it charges nothing. One
  that passes these checks is charged even if the write then fails (a pending
  invitation conflict, the invitation cap): the charge is made before the
  transaction and is not handed back.

  All from `before_transaction`: the budget lives in Postgres and
  `KilnCMS.Accounts.ThrottleStore.hit/5` refuses to run inside a transaction,
  where a rolled-back write would refund the charge.

  The mail itself is enqueued from `after_action`, inside the write's
  transaction, so a row without its mail (or a mail for a row that rolled back)
  cannot happen.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Changes.GenerateInvitationToken
  alias KilnCMS.Accounts.Checks.PlatformAdmin
  alias KilnCMS.Accounts.Errors.InvitationRefused
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.User
  alias KilnCMS.Accounts.User.Senders.SendInvitation

  @site_key :invitation_site_name

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> Ash.Changeset.before_transaction(&refuse_undeliverable(&1, context.actor))
    |> Ash.Changeset.after_action(fn changeset, invitation ->
      token = Map.fetch!(changeset.context, GenerateInvitationToken.context_key())
      site = Map.fetch!(changeset.context, @site_key)
      :ok = SendInvitation.deliver(invitation, token, context.actor, site)
      {:ok, invitation}
    end)
  end

  defp refuse_undeliverable(%{valid?: false} = changeset, _actor), do: changeset

  defp refuse_undeliverable(changeset, actor) do
    address = changeset |> Ash.Changeset.get_attribute(:email) |> to_string()
    # On `:resend` the row's own site, unchanged from `data`.
    org_id = Ash.Changeset.get_attribute(changeset, :organization_id)
    platform? = platform_admin?(changeset, actor)

    cond do
      KilnCMS.Mail.suppressed?(address, org_id: org_id) ->
        refuse(changeset, withheld_reason(platform?, :suppressed))

      not sender_allowed?(actor) ->
        refuse(changeset, :sender_budget)

      platform? ->
        if AccountThrottle.allow_mail?(:invitation, address),
          do: with_site_name(changeset, org_id),
          else: refuse(changeset, :mail_budget)

      true ->
        case AccountThrottle.allow_site_invitation?(org_id, address) do
          :allow -> with_site_name(changeset, org_id)
          {:refused, :site_share} -> refuse(changeset, :mail_budget)
          {:refused, :ceiling} -> refuse(changeset, :undeliverable)
        end
    end
  end

  # The site name, read here rather than in the transaction: a branding cache
  # miss resolves on a Cachex courier process, which must not wait on a
  # connection this write holds.
  defp with_site_name(changeset, org_id) do
    Ash.Changeset.set_context(changeset, %{
      @site_key => KilnCMS.Branding.for_org(org_id).site_name
    })
  end

  @doc """
  Whether `actor`'s invitations spend the operator's share of an address
  (`:mail_budget` then means the operator's own sending) rather than their
  site's (`:mail_budget` means the site's sending). For a caller choosing how
  to word a refusal; the same decision this change makes on the write.
  """
  @spec platform_send?(term()) :: boolean()
  def platform_send?(actor),
    do:
      PlatformAdmin.match?(
        actor,
        %{resource: Invitation, action: Ash.Resource.Info.action(Invitation, :invite)},
        []
      )

  # Whether this send is a platform admin's: decides both which per-address
  # budget it spends and what a refusal may say. The same decision the
  # policies make for this action, so a platform admin whose power the shared
  # console origin withholds spends their site's share, and is told no more,
  # like the site admin they are acting as.
  defp platform_admin?(changeset, actor),
    do: PlatformAdmin.match?(actor, %{resource: changeset.resource, action: changeset.action}, [])

  # A refusal that names a fact about the address beyond this site (the
  # instance-wide suppression list). A platform admin is told which; anyone
  # else (a site admin, #2451) only that no invitation could be sent, so their
  # own site's form can't tell them what other sites have done.
  defp withheld_reason(true, reason), do: reason
  defp withheld_reason(false, _reason), do: :undeliverable

  # A person's sends only; a system call has no sender to bound.
  defp sender_allowed?(%User{id: id}), do: AccountThrottle.allow_invitation_from?(id)
  defp sender_allowed?(_system), do: true

  defp refuse(changeset, reason),
    do:
      Ash.Changeset.add_error(
        changeset,
        InvitationRefused.exception(field: :email, reason: reason)
      )
end
