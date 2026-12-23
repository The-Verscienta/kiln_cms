defmodule KilnCMS.Accounts.RegistrationRequeueTest do
  @moduledoc """
  A registration the site's expiry turned away going back in the queue
  (#2515): `OrgMembership.:requeue_expired_registration`, run by
  `Changes.AnnouncePendingRegistration` when the applicant confirms through
  the confirmation link (and by no other confirmation), or by the applicant
  from `/account`; the `expired_at` it reads, which the expiry sets and an
  approval clears; and a new confirmation link for an expired applicant.

  The expiry itself is `KilnCMS.Accounts.RegistrationExpiryTest`; the
  `/account` page and the console badge are `KilnCMSWeb.RegistrationApprovalTest`.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ConfirmationResend
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Registrations
  alias KilnCMS.Accounts.User
  alias KilnCMS.Notifications
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.Latch

  @moduletag :capture_log

  @password "registration-requeue-123"

  defp uniq, do: System.unique_integer([:positive])

  defp address, do: "requeue-#{uniq()}@example.com"

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: address(),
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org_id, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org_id, role: role}, attrs)
    )
  end

  defp site_admin(org_id) do
    admin = user(:viewer)
    member!(admin, org_id, :admin)
    admin
  end

  # An unconfirmed applicant whose registration on `org_id` the expiry
  # turned away.
  defp expired_applicant(org_id) do
    applicant = user(:viewer, %{confirmed_at: nil})
    row = member!(applicant, org_id, :viewer, %{status: :pending, created_account: true})
    {:ok, expired} = Accounts.expire_registration(row, actor: Registrations.system())
    on_exit(fn -> AccountThrottle.reset(to_string(applicant.email)) end)
    {applicant, expired}
  end

  defp reload(row),
    do: Accounts.get_org_membership!(row.user_id, row.organization_id, authorize?: false)

  defp reload_user(user), do: Accounts.get_user!(user.id, authorize?: false)

  defp confirm(user) do
    strategy = AshAuthentication.Info.strategy!(User, :confirm_new_user)

    {:ok, token} =
      AshAuthentication.AddOn.Confirmation.confirmation_token(
        strategy,
        Ash.Changeset.new(user),
        user
      )

    AshAuthentication.Strategy.action(
      strategy,
      :confirm,
      %{"confirm" => token, "password" => @password},
      []
    )
  end

  defp reset_password(user) do
    strategy = AshAuthentication.Info.strategy!(User, :password)
    {:ok, token} = AshAuthentication.Strategy.Password.reset_token_for(strategy, user)
    password = "a-brand-new-password-#{uniq()}"

    AshAuthentication.Strategy.action(
      strategy,
      :reset,
      %{"reset_token" => token, "password" => password, "password_confirmation" => password},
      []
    )
  end

  defp magic_link(user) do
    strategy = AshAuthentication.Info.strategy!(User, :magic_link)
    {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(strategy, user)
    AshAuthentication.Strategy.action(strategy, :sign_in, %{"token" => token}, [])
  end

  # The OIDC strategy's own create, as `KilnCMS.Accounts.SsoTest` drives it:
  # it takes over an unconfirmed account at the verified address.
  defp sso(user) do
    User
    |> Ash.Changeset.for_create(
      :register_with_sso,
      %{
        user_info: %{
          "email" => to_string(user.email),
          "email_verified" => true,
          "sub" => "sub-#{uniq()}"
        },
        oauth_tokens: %{"access_token" => "tok"}
      },
      context: %{private: %{ash_authentication?: true}}
    )
    |> Ash.create()
  end

  defp invite!(org_id, email, role \\ :viewer) do
    invitation =
      Accounts.invite_to_org!(
        %{organization_id: org_id, email: to_string(email), role: role},
        actor: user(:admin)
      )

    drain_oban()
    invitation
  end

  defp accept_with_password(user, invitation) do
    Accounts.accept_invitation_with_password(
      user,
      %{
        token: invitation.__metadata__.token,
        password: @password,
        password_confirmation: @password
      },
      # authorize?: false — the accept page's own call, holding the token
      authorize?: false
    )
  end

  defp events(org_id, type) do
    KilnCMS.Security.list_events!(actor: user(:admin), tenant: org_id, page: [limit: 200])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  defp requeued_events(org_id),
    do: Enum.filter(events(org_id, :registration_queued), &(&1.metadata["requeued"] == true))

  defp notices(admin, org_id),
    do:
      admin
      |> Notifications.recent(org_id, 50)
      |> Enum.filter(&(&1.event == :registration_pending))

  setup do
    site = org("requeue")
    %{site: site, admin: site_admin(site.id)}
  end

  describe "confirming through the confirmation link" do
    test "puts the expired row back in the queue, tells the admins and records it", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)

      assert {:ok, _confirmed} = confirm(applicant)

      assert %{status: :pending, expired_at: nil, decided_at: nil} = reload(row)

      assert [event] = requeued_events(ctx.site.id)
      assert event.metadata == %{"requeued" => true}
      assert event.target_id == applicant.id
      # The system put it back: no person acted.
      assert event.actor_id == nil

      # Waiting again before the confirmation's own event and notice read it.
      assert [_confirmed] = events(ctx.site.id, :registration_confirmed)
      drain_oban()
      assert [_notice] = notices(ctx.admin, ctx.site.id)
    end

    test "never re-queues an admin's rejection", ctx do
      applicant = user(:viewer, %{confirmed_at: nil})
      row = member!(applicant, ctx.site.id, :viewer, %{status: :pending})
      {:ok, _rejected} = Accounts.reject_registration(row, %{}, actor: ctx.admin)

      assert {:ok, _confirmed} = confirm(applicant)

      assert %{status: :rejected, expired_at: nil} = reload(row)
      assert requeued_events(ctx.site.id) == []
      assert events(ctx.site.id, :registration_confirmed) == []
      drain_oban()
      assert notices(ctx.admin, ctx.site.id) == []
    end

    test "re-queues on every site the expiry turned the applicant away from", ctx do
      other = org("requeue-other")
      {applicant, row} = expired_applicant(ctx.site.id)

      other_row =
        applicant
        |> member!(other.id, :viewer, %{status: :pending})
        |> then(&Accounts.expire_registration!(&1, actor: Registrations.system()))

      assert {:ok, _confirmed} = confirm(applicant)

      assert reload(row).status == :pending
      assert reload(other_row).status == :pending
    end

    test "a re-queue that fails leaves the row rejected and still confirms", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)

      # The re-queue runs as `Registrations.system/0`; an actor with no grant
      # is refused, after the confirmation has committed.
      {result, log} =
        with_log(fn ->
          SystemActor.with_override(:registration_expiry, SystemActor.new(:nobody), fn ->
            confirm(applicant)
          end)
        end)

      assert {:ok, _confirmed} = result
      assert %DateTime{} = reload_user(applicant).confirmed_at
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert log =~ "expired registration #{row.id} not re-queued"
    end
  end

  describe "confirmations that prove only the mailbox do not re-queue" do
    test "a password reset", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)

      assert {:ok, _reset} = reset_password(applicant)

      assert %DateTime{} = reload_user(applicant).confirmed_at
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert requeued_events(ctx.site.id) == []
    end

    test "a magic-link sign-in", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)

      assert {:ok, %User{}} = magic_link(applicant)

      assert %DateTime{} = reload_user(applicant).confirmed_at
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert requeued_events(ctx.site.id) == []
    end

    test "a single sign-on takeover", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)

      assert {:ok, %User{id: id}} = sso(applicant)
      assert id == applicant.id

      assert %DateTime{} = reload_user(applicant).confirmed_at
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert requeued_events(ctx.site.id) == []
    end

    @tag :console_host_declared
    test "accepting an invitation to another site", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      invitation = invite!(Accounts.default_org_id(), applicant.email, :editor)

      assert {:ok, _accepted} = accept_with_password(applicant, invitation)

      assert %DateTime{} = reload_user(applicant).confirmed_at
      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert requeued_events(ctx.site.id) == []
    end
  end

  describe "Registrations.requeue_own/3 (the /account button)" do
    test "re-queues the applicant's own row and tells the admins, as a confirmation would", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)
      applicant = reload_user(applicant)

      # The reset confirmed the address while the row was rejected: nobody
      # was told then.
      drain_oban()
      assert notices(ctx.admin, ctx.site.id) == []
      assert events(ctx.site.id, :registration_confirmed) == []

      assert {:ok, %{status: :pending}} = Registrations.requeue_own(reload(row), applicant)

      assert [_requeued] = requeued_events(ctx.site.id)
      assert [confirmed] = events(ctx.site.id, :registration_confirmed)
      assert confirmed.target_id == applicant.id
      drain_oban()
      assert [_notice] = notices(ctx.admin, ctx.site.id)
    end

    test "a refusal tells nobody", ctx do
      applicant = user(:viewer)
      row = member!(applicant, ctx.site.id, :viewer, %{status: :pending})
      {:ok, rejected} = Accounts.reject_registration(row, %{}, actor: ctx.admin)
      drain_oban()

      assert {:error, _refused} = Registrations.requeue_own(rejected, applicant)
      assert events(ctx.site.id, :registration_confirmed) == []
      drain_oban()
      assert notices(ctx.admin, ctx.site.id) == []
    end
  end

  describe "OrgMembership.:requeue_expired_registration" do
    test "the applicant puts their own expired row back, once confirmed", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)
      applicant = reload_user(applicant)

      assert {:ok, %{status: :pending, expired_at: nil, decided_at: nil}} =
               Accounts.requeue_expired_registration(reload(row), actor: applicant)

      assert [event] = requeued_events(ctx.site.id)
      assert event.actor_id == applicant.id
      assert event.target_id == applicant.id
    end

    @tag :console_host_declared
    test "refused to anyone but the applicant and the expiry's system actor", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)

      temporary_platform_admin =
        user(:viewer, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600)
        })

      for actor <- [
            user(:viewer),
            ctx.admin,
            user(:admin),
            temporary_platform_admin,
            nil,
            SystemActor.new(:registrations),
            SystemActor.new(:invitations)
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.requeue_expired_registration(row, actor: actor)
      end

      assert %{status: :rejected, expired_at: %DateTime{}} = reload(row)
      assert requeued_events(ctx.site.id) == []
    end

    test "never undoes an admin's rejection, nor touches a waiting or approved row", ctx do
      applicant = user(:viewer)
      rejected = member!(applicant, ctx.site.id, :viewer, %{status: :pending})
      {:ok, _} = Accounts.reject_registration(rejected, %{}, actor: ctx.admin)

      waiting = member!(applicant, org("requeue-waiting").id, :viewer, %{status: :pending})
      active = member!(applicant, org("requeue-active").id, :viewer)

      for row <- [rejected, waiting, active], actor <- [applicant, Registrations.system()] do
        assert {:error, error} = Accounts.requeue_expired_registration(reload(row), actor: actor)
        assert RegistrationRefused.reason(error) == :not_expired
      end

      assert reload(rejected).status == :rejected
      assert reload(waiting).status == :pending
      assert reload(active).status == :active
    end

    test "refused while the applicant is unconfirmed, or once the account is erased", ctx do
      {_applicant, row} = expired_applicant(ctx.site.id)

      assert {:error, error} =
               Accounts.requeue_expired_registration(row, actor: Registrations.system())

      assert RegistrationRefused.reason(error) == :unconfirmed

      {erased, erased_row} = expired_applicant(ctx.site.id)

      Ash.Seed.update!(erased, %{
        confirmed_at: DateTime.utc_now(),
        anonymized_at: DateTime.utc_now()
      })

      assert {:error, error} =
               Accounts.requeue_expired_registration(erased_row, actor: Registrations.system())

      assert RegistrationRefused.reason(error) == :erased
      assert reload(row).status == :rejected
      assert reload(erased_row).status == :rejected
    end
  end

  describe "decisions after an expiry" do
    test "an admin's approval clears expired_at", ctx do
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)

      assert {:ok, _approved} = Accounts.approve_registration(row, %{}, actor: ctx.admin)
      assert %{status: :active, expired_at: nil, decided_at: %DateTime{}} = reload(row)
    end

    # An invitation sent before the expiry is not older news than a decision:
    # nobody decided anything.
    @tag :console_host_declared
    test "invite, expire, accept: the invitation still lets them in", ctx do
      applicant = user(:viewer, %{confirmed_at: nil})
      row = member!(applicant, ctx.site.id, :viewer, %{status: :pending, created_account: true})
      invitation = invite!(ctx.site.id, applicant.email)
      {:ok, _expired} = Accounts.expire_registration(row, actor: Registrations.system())

      assert {:ok, _accepted} = accept_with_password(applicant, invitation)

      assert %{status: :active, expired_at: nil} = reload(row)
    end

    test "approve and re-queue in flight at once: the approval stands either way", ctx do
      test_pid = self()
      start_supervised!({Latch, name: :requeue_race, listener: test_pid}, id: :approve_first)
      start_supervised!({Latch, name: :requeue_race_2, listener: test_pid}, id: :requeue_first)

      # The approval holds the row after writing it; the re-queue, from a
      # struct that still reads rejected-by-expiry, waits and is refused.
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)

      held =
        row
        |> Ash.Changeset.new()
        |> Ash.Changeset.after_action(fn _changeset, record ->
          Latch.enter(:requeue_race)
          {:ok, record}
        end)

      approve = Task.async(fn -> Accounts.approve_registration(held, %{}, actor: ctx.admin) end)
      assert_receive {:latch_started, :requeue_race, 1}, 2_000

      requeue =
        Task.async(fn ->
          Accounts.requeue_expired_registration(row, actor: Registrations.system())
        end)

      assert [_] = Latch.release_all(:requeue_race)
      assert {:ok, %{status: :active}} = Task.await(approve)
      assert {:error, error} = Task.await(requeue)
      assert RegistrationRefused.reason(error) == :not_expired
      assert %{status: :active, expired_at: nil} = reload(row)

      # The other order: the re-queue holds the row; the approval waits, then
      # decides the row as it now stands (waiting), and is the last word.
      {applicant, row} = expired_applicant(ctx.site.id)
      {:ok, _reset} = reset_password(applicant)

      held =
        row
        |> Ash.Changeset.new()
        |> Ash.Changeset.after_action(fn _changeset, record ->
          Latch.enter(:requeue_race_2)
          {:ok, record}
        end)

      requeue =
        Task.async(fn ->
          Accounts.requeue_expired_registration(held, actor: Registrations.system())
        end)

      assert_receive {:latch_started, :requeue_race_2, 1}, 2_000
      approve = Task.async(fn -> Accounts.approve_registration(row, %{}, actor: ctx.admin) end)

      assert [_] = Latch.release_all(:requeue_race_2)
      assert {:ok, %{status: :pending}} = Task.await(requeue)
      assert {:ok, %{status: :active}} = Task.await(approve)
      assert %{status: :active, expired_at: nil} = reload(row)
      refute_received {:latch_timeout, _, _}
    end
  end

  describe "a new confirmation link (ConfirmationResend)" do
    test "is sent to an applicant whose only registration expired", ctx do
      {applicant, _row} = expired_applicant(ctx.site.id)
      assert {:ok, %{email: email}} = ConfirmationResend.request(applicant, ctx.site)
      assert email == to_string(applicant.email)
    end

    test "is refused when the only registration was rejected by an admin", ctx do
      applicant = user(:viewer, %{confirmed_at: nil})
      row = member!(applicant, ctx.site.id, :viewer, %{status: :pending})
      {:ok, _rejected} = Accounts.reject_registration(row, %{}, actor: ctx.admin)

      assert {:error, :not_pending} = ConfirmationResend.request(applicant, ctx.site)
    end
  end
end
