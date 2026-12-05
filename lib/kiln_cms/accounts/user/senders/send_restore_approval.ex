defmodule KilnCMS.Accounts.User.Senders.SendRestoreApproval do
  @moduledoc """
  The mail an account gets when a platform admin approves it after a database
  restore held it (`KilnCMS.Accounts.Changes.ApproveRestoreHold`): a link to
  set a new password, and why one is needed.

  Not the ordinary reset mail, which says "you asked for this": here nobody
  asked. The restore removed the account's password and passkeys, an
  administrator has let it back in, and the owner chooses a new password. The
  authenticator app is untouched, so the mail says it still works.

  The token is an ordinary reset token (`KilnCMS.Accounts.PasswordResetMail`
  mints it and charges the address's reset-mail budget), so the link works
  and expires like any other reset link. English, like the other account
  mail. `tenant` brands it; `nil` is the operator default.
  """
  use KilnCMSWeb, :verified_routes

  import Swoosh.Email

  alias KilnCMS.Accounts
  alias KilnCMS.Mail

  @doc "Queue the mail for `user`, with the reset `token`, in `tenant`'s branding."
  @spec deliver(Accounts.User.t(), String.t(), term()) :: :ok
  def deliver(user, token, tenant) do
    site = KilnCMS.Branding.for_org(tenant).site_name

    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to_string(user.email))
    |> subject("Set a new password for your #{site} account")
    |> html_body(body(escape(site), url(~p"/password-reset/#{token}")))
    |> Mail.enqueue!(user_id: user.id)

    :ok
  end

  defp body(site, link) do
    """
    <p>#{site} was restored from a backup, and your account was held until an
    administrator approved it. An administrator has now approved it.</p>
    <p>Set a new password to sign in:</p>
    <p><a href="#{link}">#{link}</a></p>
    <p>Your authenticator app still works. Passkeys were removed, so add yours
    again after you sign in.</p>
    """
  end

  defp escape(text), do: text |> Phoenix.HTML.html_escape() |> Phoenix.HTML.safe_to_string()
end
