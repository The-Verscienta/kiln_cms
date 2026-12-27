defmodule KilnCMS.Accounts.ConfirmationResend do
  @moduledoc """
  A new confirmation email for a signed-in, unconfirmed account (#2607).

  The confirmation add-on mails a link once, at registration, and offers no way
  to send another. The link lasts `lifetime/0` (the add-on's default, three
  days); after that, before this module, the only way to confirm was a password
  reset. `/account` (`KilnCMSWeb.AccountLive`) offers this to an applicant whose
  registration waits on the confirmation (#2516), next to the reset.

  ## What one request does

    1. Re-reads the account and its registrations. The session's copy is as
       old as the sign-in, and the page's as old as its mount: an account
       confirmed since (in another tab, by a reset), erased (a rejected
       registration, #2774), held after a restore, or no longer waiting on a
       `:pending` registration (or on one the site's expiry turned away,
       #2515, which confirming puts back in the queue) gets nothing: no token, no mail, no budget
       spent. The refusals are `KilnCMS.Accounts.PasswordResetMail`'s, for
       the same reasons: an erased account has no owner to mail, and a held
       one's tokens are refused by `Changes.RefuseRestoreHeldToken`.
    2. Charges `AccountThrottle.allow_mail?(:confirmation_resend, email)`, one
       unit per send, before anything is minted. The charge lives here and not
       in the LiveView so that every caller, and a replayed socket event, pays
       it: three a window per address, however the request arrives. A refusal
       is logged by the throttle.
    3. Mints a token with `AshAuthentication.AddOn.Confirmation.confirmation_token/4`
       on a plain changeset: no monitored field is changing, so the token
       stores no change and confirming it only sets `confirmed_at`. Confirming
       still asks for the sign-up password (`:confirm_new_user`, #2594), so a
       link that reaches the address's owner after a stranger registered it
       confirms nothing on the click alone.
    4. Hands the token to the strategy's own sender, branded for `org`.

  Older links are left valid. They expire on their own, and revoking them would
  make the mail a user is reading stop working because they asked for another.

  The registration and OIDC identity-link confirmations go through the add-on
  and are not charged here.
  """

  require Logger

  alias AshAuthentication.AddOn.Confirmation
  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.Changes.RefuseClosedConfirmation
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User

  @strategy :confirm_new_user

  @typedoc "How long a confirmation link works: `{count, unit}`."
  @type lifetime :: {pos_integer(), :days | :hours | :minutes | :seconds}

  @doc """
  Mails `user` a new confirmation link, branded for `org` (a site, its id, or
  `nil` for the main site).

    * `{:ok, %{email: email, lifetime: lifetime}}` — sent to `email`;
    * `{:error, :already_confirmed}` — nothing sent, nothing charged;
    * `{:error, :not_pending}` — no registration waits on the confirmation;
    * `{:error, :erased}` / `{:error, :restore_held}` — as
      `PasswordResetMail.send/3`; nothing sent, nothing charged;
    * `{:error, :throttled}` — the address's budget is spent; nothing sent;
    * `{:error, :not_found}` — the account cannot be read any more;
    * `{:error, :send_failed}` — the token or the mail could not be made.
      The attempt was charged all the same: the throttle has no refund, and
      a charge that could be handed back would no longer be one atomic
      increment-and-compare (`AccountThrottle`'s moduledoc).
  """
  @spec request(User.t(), struct() | Ash.UUID.t() | nil) ::
          {:ok, %{email: String.t(), lifetime: lifetime()}}
          | {:error,
             :already_confirmed
             | :not_pending
             | :erased
             | :restore_held
             | :closed
             | :throttled
             | :not_found
             | :send_failed}
  def request(%User{id: id} = actor, org) do
    with {:ok, user} <- reread(id, actor),
         :ok <- unconfirmed(user),
         :ok <- not_erased(user),
         :ok <- not_held(user),
         :ok <- pending(user),
         :ok <- site_open(user) do
      charge_and_send(user, org_id(org))
    end
  end

  @doc "How long a confirmation link works, as the strategy configures it."
  @spec lifetime() :: lifetime()
  def lifetime do
    case strategy().token_lifetime do
      {count, unit} -> {count, unit}
      # The add-on reads a bare integer as hours.
      hours when is_integer(hours) -> {hours, :hours}
    end
  end

  defp reread(id, actor) do
    case Accounts.get_user(id, actor: actor) do
      {:ok, %User{} = user} -> {:ok, user}
      _missing -> {:error, :not_found}
    end
  end

  defp unconfirmed(%User{confirmed_at: nil}), do: :ok
  defp unconfirmed(%User{}), do: {:error, :already_confirmed}

  defp not_erased(%User{anonymized_at: nil}), do: :ok
  defp not_erased(%User{}), do: {:error, :erased}

  defp not_held(user),
    do: if(RestoreHold.held?(user), do: {:error, :restore_held}, else: :ok)

  # The account's own rows, read as the account (`/account` reads them the
  # same way). A `:pending` registration waits on the confirmation, and so
  # does one the site's expiry turned away (#2515): confirming through the
  # link puts it back in the queue. Never a row an admin rejected.
  defp pending(user) do
    case Accounts.list_memberships_for_user(user.id, actor: user) do
      {:ok, memberships} ->
        if Enum.any?(memberships, &(&1.status == :pending or Registrations.expired?(&1))),
          do: :ok,
          else: {:error, :not_pending}

      _unreadable ->
        {:error, :not_pending}
    end
  end

  # A site the account signed up on has closed registration, so the link
  # could not confirm anything (`Changes.RefuseClosedConfirmation`): no mail,
  # and no charge to the address's budget. An unreadable setting sends, and
  # the confirmation itself decides.
  defp site_open(user) do
    if RefuseClosedConfirmation.verdict(user.id) == :closed,
      do: {:error, :closed},
      else: :ok
  end

  defp charge_and_send(user, org_id) do
    email = to_string(user.email)

    if AccountThrottle.allow_mail?(:confirmation_resend, email) do
      send_link(user, email, org_id)
    else
      {:error, :throttled}
    end
  end

  defp send_link(user, email, org_id) do
    strategy = strategy()
    {sender, send_opts} = strategy.sender

    with {:ok, token} <- Confirmation.confirmation_token(strategy, Ash.Changeset.new(user), user),
         :ok <- sent(sender.send(user, token, Keyword.put(send_opts, :tenant, org_id))) do
      {:ok, %{email: email, lifetime: lifetime()}}
    else
      failure ->
        # Never the token: only that one could not be issued or mailed.
        Logger.error("Confirmation resend for user #{user.id} failed: #{failure_kind(failure)}")

        {:error, :send_failed}
    end
  rescue
    error ->
      Logger.error("Confirmation resend for user #{user.id} failed: #{inspect(error.__struct__)}")

      {:error, :send_failed}
  end

  # The add-on accepts `:ok`, `{:ok, _}` and any other non-error value as sent
  # (`ConfirmationHookChange`); this agrees.
  defp sent({:error, reason}), do: {:error, reason}
  defp sent(_sent), do: :ok

  defp failure_kind({:error, %{__struct__: struct}}), do: inspect(struct)
  defp failure_kind(_other), do: "send refused"

  defp org_id(%{id: id}), do: id
  defp org_id(id), do: id

  defp strategy, do: AshAuthentication.Info.strategy!(User, @strategy)
end
