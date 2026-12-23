defmodule KilnCMS.Accounts.Changes.AnnouncePendingRegistration do
  @moduledoc """
  Tells a site's admins that someone is waiting for their approval (#2251),
  at the moment the applicant confirms their address.

  A registration waits from the moment it is created, but it cannot be
  approved until the address is confirmed (`DecideRegistration`), so that is
  when an admin has something to do. Declared on every `User` update rather
  than on `:confirm_new_user` alone, because five update actions confirm an
  unconfirmed account — `:confirm_new_user`, `:reset_password_with_token` (the
  reset link proves the address too), `:accept_invitation_with_password`,
  `:take_over_by_magic_link` and `:take_over_by_sso` (the list
  `Changes.LockAccount` is declared for on `User`) — and a list of actions is
  a list to forget one from.

  ## Re-queueing a registration the expiry turned away (#2515)

  On `:confirm_new_user` only, the hook first puts back in the queue every
  registration of the applicant's that the site's expiry rejected
  (`KilnCMS.Accounts.Registrations.requeue_expired/1`, as the
  `:registration_expiry` system actor), so those rows are `:pending` when the
  event and the announcement below read them, and their admins hear about
  them as about any applicant who just confirmed. Only that action: the
  confirmation link asks for the sign-up password, so it proves both the
  mailbox and the person who registered. A reset, a magic link, a single
  sign-on takeover or an invitation proves the mailbox only, and whoever
  holds it may not be the applicant; such an applicant asks to be
  considered again on `/account` instead. Best effort: a row that cannot be
  re-queued stays rejected, which fails closed, and the confirmation stands.

  Updates only. Every create that confirms (`:register_with_sso`,
  `:register_with_site_sso`, `:register_with_invitation`, `:bootstrap_admin`)
  makes an account that has no pending registration yet: only
  `:register_with_password` queues one, and it leaves the account
  unconfirmed. A later path that queues a confirmed account (a site's own
  single sign-on) calls `KilnCMS.Notifications.Registrations.announce_org/1`
  itself, after its commit.

  The hook is attached only when the row was unconfirmed, and fires only when
  the result is confirmed. The result is the place to look: AshAuthentication
  sets `confirmed_at` in a `before_action`, after this change has run.

  The announcement goes through `KilnCMS.AfterCommit.run/1` from an
  `after_transaction` hook, on success only: it writes notification rows and
  queues mail, and none of that may roll back, or fail, the confirmation that
  caused it. `KilnCMS.Notifications.Registrations.announce/1` never raises.

  The same hook records a `:registration_confirmed` security event in the log
  of every site where the applicant waits (#2515), which raises that site's
  `registration_pending` alert (`KilnCMS.Security.Alerts`). Read after the
  commit too, so a row the same transaction approved (an unconfirmed
  applicant accepting an invitation to the site it waits on) is not waiting
  any more and raises nothing; and recorded with
  `KilnCMS.Security.Recorder.record_after_commit/2`, which never raises, so a
  failed audit write cannot fail the confirmation.

  `atomic/3` leaves the changeset alone: no update that runs atomically sets
  `confirmed_at`, and without it every atomic `User` update would be refused.
  """
  use Ash.Resource.Change

  alias KilnCMS.Accounts
  alias KilnCMS.AfterCommit
  alias KilnCMS.Notifications.Registrations
  alias KilnCMS.Security.Recorder

  require Logger

  @impl true
  def change(%{data: %{confirmed_at: nil}} = changeset, _opts, _context) do
    requeue? = changeset.action.name == :confirm_new_user

    Ash.Changeset.after_transaction(changeset, fn
      changeset, {:ok, %{confirmed_at: %DateTime{}} = user} = result ->
        request = changeset.context[Recorder.context_key()]

        AfterCommit.run(fn -> after_confirmed(user, request, requeue?) end)

        result

      _changeset, result ->
        result
    end)
  end

  def change(changeset, _opts, _context), do: changeset

  # The re-queue first, so the rows it puts back are `:pending` when the
  # event and the announcement read them.
  defp after_confirmed(user, request, requeue?) do
    if requeue?, do: Accounts.Registrations.requeue_expired(user)
    record_confirmed(user, request)
    Registrations.announce(user)
  end

  # One `:registration_confirmed` per site the applicant waits on, read as the
  # applicant (the self-only read admits their own rows). Never raises.
  defp record_confirmed(user, request) do
    case Accounts.list_memberships_for_user(user.id, actor: user, authorize_with: :error) do
      {:ok, memberships} ->
        memberships
        |> Enum.filter(&(&1.status == :pending))
        |> Enum.map(& &1.organization_id)
        |> Enum.uniq()
        |> Enum.each(fn org_id ->
          Recorder.record_after_commit(:registration_confirmed,
            tenant: org_id,
            user: user,
            target_type: "user",
            target_id: user.id,
            request: request
          )
        end)

      {:error, error} ->
        Logger.error(
          "registration_confirmed not recorded: could not read the applicant's memberships: " <>
            Exception.message(error)
        )
    end
  rescue
    error ->
      Logger.error("registration_confirmed not recorded: #{Exception.message(error)}")
      :ok
  end

  @impl true
  def atomic(changeset, _opts, _context), do: {:ok, changeset}
end
