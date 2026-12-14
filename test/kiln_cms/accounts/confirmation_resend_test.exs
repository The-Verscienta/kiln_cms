defmodule KilnCMS.Accounts.ConfirmationResendTest do
  @moduledoc """
  A new confirmation email for a signed-in, unconfirmed applicant (#2607):
  what is sent, what the link does, and every way a request is refused
  without spending the address's budget or mailing anything.

  The `/account` control is `KilnCMSWeb.RegistrationApprovalTest`.
  """
  use KilnCMS.DataCase, async: true

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.ConfirmationResend
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Notifications

  @moduletag :capture_log

  @password "confirmation-resend-123"
  # The shipped budget: config/test.exs does not override this one.
  @budget AccountThrottle.defaults()[:confirmation_resend_mail_budget]

  defp uniq, do: System.unique_integer([:positive])

  defp user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "resend-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp row(user, org_id, role, status) do
    Ash.Seed.seed!(OrgMembership, %{
      user_id: user.id,
      organization_id: org_id,
      role: role,
      status: status
    })
  end

  # An unconfirmed applicant waiting on `site`, with the address's budget
  # forgotten afterwards.
  defp applicant(site, attrs \\ %{}) do
    user = user(attrs)
    row(user, site.id, :viewer, :pending)
    on_exit(fn -> AccountThrottle.reset(to_string(user.email)) end)
    user
  end

  defp spent(user),
    do:
      ThrottleStore.spent(
        "mail:confirmation_resend",
        AccountThrottle.digest(to_string(user.email))
      )

  # Every mail the drained jobs delivered to this process, oldest first.
  defp delivered do
    KilnCMS.DataCase.drain_oban()
    collect([])
  end

  defp collect(acc) do
    receive do
      {:email, email} -> collect([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp to(user, mails),
    do: Enum.filter(mails, &(&1.to == [{"", to_string(user.email)}]))

  defp token_in(mail) do
    [_, token] = Regex.run(~r{/confirm_new_user/([^"<\s]+)}, mail.html_body)
    token
  end

  defp confirm(token) do
    AshAuthentication.Strategy.action(
      AshAuthentication.Info.strategy!(User, :confirm_new_user),
      :confirm,
      %{"confirm" => token, "password" => @password},
      []
    )
  end

  setup do
    %{site: org("resend")}
  end

  test "mails a fresh link, branded for the site it is asked on", %{site: site} do
    CMS.save_site_branding!(%{site_name: "Resend Site #{uniq()}"},
      authorize?: false,
      tenant: site.id
    )

    user = applicant(site)
    email = to_string(user.email)

    assert {:ok, %{email: ^email, lifetime: {3, :days}}} =
             ConfirmationResend.request(user, site)

    assert [mail] = to(user, delivered())

    assert mail.subject ==
             "Confirm your email address for #{KilnCMS.Branding.for_org(site).site_name}"

    assert mail.html_body =~ "/confirm_new_user/"
    assert mail.html_body =~ "If you didn't create this account, you can ignore this email."
    assert spent(user) == 1
  end

  # The page says "It works for 3 days." from this, not from a constant.
  test "the lifetime is the strategy's, three days as shipped" do
    assert ConfirmationResend.lifetime() == {3, :days}

    assert AshAuthentication.Info.strategy!(User, :confirm_new_user).token_lifetime ==
             {3, :days}
  end

  test "the new link confirms with the sign-up password and announces the applicant",
       %{site: site} do
    admin = user(%{confirmed_at: DateTime.utc_now()})
    row(admin, site.id, :admin, :active)
    user = applicant(site)

    assert {:ok, _sent} = ConfirmationResend.request(user, site)
    [mail] = to(user, delivered())

    # Not on a click alone: the password chosen at sign-up is still asked for.
    assert {:error, _} =
             AshAuthentication.Strategy.action(
               AshAuthentication.Info.strategy!(User, :confirm_new_user),
               :confirm,
               %{"confirm" => token_in(mail), "password" => "not-the-password-1"},
               []
             )

    assert {:ok, confirmed} = confirm(token_in(mail))
    assert confirmed.confirmed_at
    # The address is the one it was: the token carries no change.
    assert confirmed.email == user.email

    delivered()

    assert [_notice] =
             admin
             |> Notifications.recent(site.id, 50)
             |> Enum.filter(&(&1.event == :registration_pending))
  end

  test "an older link keeps working after a new one is sent", %{site: site} do
    user = applicant(site)

    assert {:ok, _} = ConfirmationResend.request(user, site)
    [older] = to(user, delivered())
    assert {:ok, _} = ConfirmationResend.request(user, site)
    [_newer] = to(user, delivered())

    assert {:ok, %{confirmed_at: %DateTime{}}} = confirm(token_in(older))
  end

  test "an account confirmed since the session was read gets nothing", %{site: site} do
    user = applicant(site)
    # The struct the session holds still says unconfirmed; the row does not.
    Ecto.Adapters.SQL.query!(
      KilnCMS.Repo,
      "UPDATE users SET confirmed_at = now() WHERE id = $1",
      [Ecto.UUID.dump!(user.id)]
    )

    assert user.confirmed_at == nil
    assert {:error, :already_confirmed} = ConfirmationResend.request(user, site)
    assert to(user, delivered()) == []
    assert spent(user) == 0
  end

  test "no pending registration, or a rejected one, gets nothing", %{site: site} do
    bare = user()
    on_exit(fn -> AccountThrottle.reset(to_string(bare.email)) end)
    assert {:error, :not_pending} = ConfirmationResend.request(bare, site)

    rejected = user()
    row(rejected, site.id, :viewer, :rejected)
    on_exit(fn -> AccountThrottle.reset(to_string(rejected.email)) end)
    assert {:error, :not_pending} = ConfirmationResend.request(rejected, site)

    assert to(bare, delivered()) == []
    assert to(rejected, delivered()) == []
    assert spent(bare) == 0
    assert spent(rejected) == 0
  end

  test "an erased account and a restore-held one get nothing", %{site: site} do
    erased = applicant(site, %{anonymized_at: DateTime.utc_now()})
    assert {:error, :erased} = ConfirmationResend.request(erased, site)

    held =
      applicant(site, %{
        hashed_password: KilnCMS.Accounts.RestoreHold.sentinel(DateTime.utc_now())
      })

    assert {:error, :restore_held} = ConfirmationResend.request(held, site)

    assert to(erased, delivered()) == []
    assert to(held, delivered()) == []
    assert spent(erased) == 0
    assert spent(held) == 0
  end

  describe "the per-address budget" do
    test "refuses the request past the budget, logs it, and enqueues nothing", %{site: site} do
      user = applicant(site)

      for _ <- 1..@budget, do: assert({:ok, _} = ConfirmationResend.request(user, site))
      assert length(to(user, delivered())) == @budget

      log =
        capture_log(fn ->
          assert {:error, :throttled} = ConfirmationResend.request(user, site)
        end)

      assert log =~ "Suppressed a confirmation_resend mail"
      refute log =~ to_string(user.email)
      assert to(user, delivered()) == []
    end

    test "is the address's, whatever its case", %{site: site} do
      user = applicant(site)

      for _ <- 1..@budget,
          do:
            AccountThrottle.allow_mail?(
              :confirmation_resend,
              String.upcase(to_string(user.email))
            )

      assert {:error, :throttled} = ConfirmationResend.request(user, site)
    end

    # Anyone can register an account for any address. A stranger who did, and
    # spends this budget, must not also spend the owner's way in: a reset.
    test "leaves the address's password-reset budget alone", %{site: site} do
      user = applicant(site)
      email = to_string(user.email)
      for _ <- 1..@budget, do: AccountThrottle.allow_mail?(:confirmation_resend, email)

      assert {:error, :throttled} = ConfirmationResend.request(user, site)
      assert AccountThrottle.allow_mail?(:password_reset, email)
    end
  end
end
