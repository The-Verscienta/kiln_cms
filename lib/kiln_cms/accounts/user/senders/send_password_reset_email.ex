defmodule KilnCMS.Accounts.User.Senders.SendPasswordResetEmail do
  @moduledoc """
  Sends a password reset email.

  Requests are budgeted per address (#478). A reset request is not a
  credential-stuffing vector — it is a mailbomb: anyone can name any address,
  and the per-IP limit alone doesn't stop a distributed sender. Enforced here
  rather than on the action because the sender is the outbound boundary every
  entry point passes through, and it is the mail, not the request, that costs
  the recipient something.

  `budget_checked?: true` means the caller has **already charged** this address's
  budget and was allowed; only `KilnCMS.Accounts.AdminPasswordReset` passes it.
  It is not a bypass — the budget is still spent, exactly once — it exists so the
  admin path can refuse *truthfully* when the budget is gone, instead of this
  sender dropping the mail after the console has reported it sent.

  An account held after a restore (`KilnCMS.Accounts.RestoreHold`) is sent
  nothing, silently, as an unknown address is: a reset link would let it set
  a password without a platform admin's approval. The request never gets
  here for one: it looks the address up through `User.:get_unheld_by_email`,
  which finds no held account, so no token is minted either. This is the
  backstop for any other caller; through the strategy it is unreachable.
  """

  use AshAuthentication.Sender
  use KilnCMSWeb, :verified_routes

  import Swoosh.Email

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Mail

  @impl true
  def send(user, token, opts) do
    if RestoreHold.held?(user), do: :ok, else: deliver(user, token, opts)
  end

  defp deliver(user, token, opts) do
    # White-label branding (#48). Note the read-based reset path
    # (`RequestPasswordResetPreparation`) does NOT thread a tenant, so this can
    # legitimately be nil — `for_org/1` then resolves the operator default.
    site = KilnCMS.Branding.for_org(opts[:tenant]).site_name
    address = to_string(user.email)

    # `Keyword.get`, not `opts[...]`: the opt is absent on every path but the
    # admin one, and `nil or …` raises rather than falling through to the budget.
    # When the caller already charged the budget (and was allowed), charging it
    # again here would spend two units per admin reset.
    budget_checked? = Keyword.get(opts, :budget_checked?, false)

    if budget_checked? or AccountThrottle.allow_mail?(:password_reset, address) do
      new()
      |> from(Application.fetch_env!(:kiln_cms, :email_from))
      |> to(address)
      |> subject("Reset your #{site} password")
      |> html_body(body(token: token))
      |> Mail.enqueue!(user_id: user.id)
    else
      # Silently, and identically to the address-doesn't-exist path: the request
      # action already answers `:ok` either way so it can't be used to probe for
      # accounts, and a "you're being throttled" answer would undo that.
      :ok
    end
  end

  defp body(params) do
    url = url(~p"/password-reset/#{params[:token]}")

    """
    <p>Click this link to reset your password:</p>
    <p><a href="#{url}">#{url}</a></p>
    """
  end
end
