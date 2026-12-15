defmodule KilnCMS.Accounts.User.Senders.SendNewUserConfirmationEmail do
  @moduledoc """
  Sends an email for a new user to confirm their email address.
  """

  use AshAuthentication.Sender
  use KilnCMSWeb, :verified_routes

  import Swoosh.Email

  alias KilnCMS.Mail

  @impl true
  def send(user, token, opts) do
    new()
    |> from(Application.fetch_env!(:kiln_cms, :email_from))
    |> to(to_string(user.email))
    |> subject(subject(opts))
    |> html_body(body(token, opts))
    |> Mail.enqueue!(user_id: user.id)
  end

  # `opts[:confirmation_type]` is `:identity_link` when an OAuth2/OIDC
  # sign-in whose email matches this already-registered account is asking
  # to be linked (the strategy's `on_untrusted_email_match :confirm`).
  # Confirming grants that provider login access to this account, so make
  # the copy unambiguous about who is asking and what it does.
  defp subject(opts) do
    case opts[:confirmation_type] do
      :identity_link ->
        "Confirm linking your #{opts[:provider]} login"

      _ ->
        # White-label branding (#48) — name the site the account is on, so a
        # recipient with accounts on several tenants knows which one this is.
        "Confirm your email address for #{KilnCMS.Branding.for_org(opts[:tenant]).site_name}"
    end
  end

  defp body(token, opts) do
    url = url(~p"/confirm_new_user/#{token}")

    case opts[:confirmation_type] do
      :identity_link ->
        """
        <p>Someone signed in with #{opts[:provider]} using your email address
        and wants to link it to your account.</p>
        <p>If this was you, confirm here: <a href="#{url}">#{url}</a></p>
        <p>If it wasn't you, ignore this email - nothing has changed.</p>
        """

      _ ->
        """
        <p>Click this link to confirm your email:</p>
        <p><a href="#{url}">#{url}</a></p>
        <p>If you didn't create this account, you can ignore this email.</p>
        """
    end
  end
end
