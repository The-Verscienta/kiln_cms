defmodule KilnCMS.Accounts.RegistrationClosedTest do
  @moduledoc """
  A site that closed registration (`KilnCMS.CMS.SiteRegistration`
  `registration_closed`): no password sign-up, no first membership through
  its own single sign-on, and no confirmation for an account that signed up
  before it closed. Invitations, people who already belong, and every other
  site are untouched.

  `async: false`: the default site's registration setting is shared.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]
  import Swoosh.TestAssertions

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Changes.RefuseClosedConfirmation
  alias KilnCMS.Accounts.Errors.RegistrationRefused
  alias KilnCMS.Accounts.Invitation
  alias KilnCMS.Accounts.Invitations
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.RegistrationPolicy
  alias KilnCMS.Accounts.SiteSso.Admission
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.SiteSsoFixtures, as: F

  @moduletag :console_host_declared
  @moduletag :capture_log

  @password "registration-password-123"
  @new_password "another-password-456"

  defp uniq, do: System.unique_integer([:positive])
  defp default_id, do: Accounts.default_org_id()

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "closed-#{uniq()}@example.com",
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

  defp settings!(org_id, attrs),
    do: CMS.save_site_registration!(attrs, actor: user(:admin), tenant: org_id)

  defp close!(org_id), do: settings!(org_id, %{registration_closed: true})
  defp open!(org_id), do: settings!(org_id, %{registration_closed: false})

  defp password, do: AshAuthentication.Info.strategy!(User, :password)
  defp confirmation, do: AshAuthentication.Info.strategy!(User, :confirm_new_user)
  defp magic_link, do: AshAuthentication.Info.strategy!(User, :magic_link)

  defp register(email, opts) do
    AshAuthentication.Strategy.action(
      password(),
      :register,
      %{"email" => email, "password" => @password, "password_confirmation" => @password},
      opts
    )
  end

  defp register!(opts) do
    {:ok, user} = register("sign-up-#{uniq()}@example.com", opts)
    user
  end

  defp confirm(user) do
    {:ok, token} =
      AshAuthentication.AddOn.Confirmation.confirmation_token(
        confirmation(),
        Ash.Changeset.new(user),
        user
      )

    AshAuthentication.Strategy.action(
      confirmation(),
      :confirm,
      %{"confirm" => token, "password" => @password},
      []
    )
  end

  defp reset(user) do
    {:ok, token} = AshAuthentication.Strategy.Password.reset_token_for(password(), user)

    AshAuthentication.Strategy.action(
      password(),
      :reset,
      %{
        "reset_token" => token,
        "password" => @new_password,
        "password_confirmation" => @new_password
      },
      []
    )
  end

  defp magic_sign_in(user) do
    {:ok, token} = AshAuthentication.Strategy.MagicLink.request_token_for(magic_link(), user)
    AshAuthentication.Strategy.action(magic_link(), :sign_in, %{"token" => token}, [])
  end

  defp flush_mail do
    receive do
      {:email, _email} -> flush_mail()
    after
      0 -> :ok
    end
  end

  defp rows(user), do: Accounts.list_memberships_for_user!(user.id, authorize?: false)
  defp reload(user), do: Accounts.get_user!(user.id, authorize?: false)
  defp confirmed?(user), do: match?(%DateTime{}, reload(user).confirmed_at)

  defp no_account?(email),
    do: match?({:error, _}, Accounts.get_user_by_email(email, authorize?: false))

  defp claims(email), do: %{"email" => email, "email_verified" => true, "sub" => "s-#{uniq()}"}

  defp invitation!(org, email, sender) do
    Ash.Seed.seed!(Invitation, %{
      organization_id: org.id,
      email: email,
      role: :editor,
      invited_by_id: sender.id,
      token_hash: Invitations.hash(Invitations.generate_token()),
      expires_at: Invitations.expiry(),
      last_sent_at: DateTime.utc_now(),
      sent_count: 1
    })
  end

  describe "the setting" do
    test "is off for a site with no row, and for a row that never set it" do
      site = org("closed-default")
      assert {:ok, false} = RegistrationPolicy.closed(site.id)

      settings!(site.id, %{approval_required: true})
      assert {:ok, false} = RegistrationPolicy.closed(site.id)

      assert {:ok, %{registration_closed: false, approval_required: true}} =
               RegistrationPolicy.settings(site.id)
    end

    test "stays closed through a save that does not name it" do
      site = org("closed-partial")
      close!(site.id)

      settings!(site.id, %{approval_required: true})

      assert {:ok, %{registration_closed: true, approval_required: true}} =
               RegistrationPolicy.settings(site.id)

      # Only a save that names it opens the site.
      open!(site.id)
      assert {:ok, false} = RegistrationPolicy.closed(site.id)
    end

    test "is one site's: closing it leaves every other site open" do
      closed = org("closed-one")
      other = org("closed-other")
      close!(closed.id)

      assert {:ok, true} = RegistrationPolicy.closed(closed.id)
      assert {:ok, false} = RegistrationPolicy.closed(other.id)
    end

    test "is refused to anyone but an admin of the site" do
      site = org("closed-authz")
      editor = user(:viewer)
      member!(editor, site.id, :editor)

      for actor <- [editor, user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.save_site_registration(%{registration_closed: true},
                   actor: actor,
                   tenant: site.id
                 )
      end

      assert {:ok, false} = RegistrationPolicy.closed(site.id)
    end

    test "cannot be read counts as unavailable, never as open" do
      site = org("closed-unreadable")

      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert {:error, :unavailable} = RegistrationPolicy.closed(site.id)
      end)
    end
  end

  describe "a password sign-up on a closed site" do
    test "is refused, and creates no account, membership or mail" do
      site = org("closed-sign-up")
      close!(site.id)
      email = "refused-#{uniq()}@example.com"

      assert {:error, error} = register(email, tenant: site)
      assert RegistrationRefused.reason(error) == :closed
      assert no_account?(email)
      assert_no_email_sent()
    end

    test "answers an address that has an account exactly as one that has none" do
      site = org("closed-known")
      close!(site.id)
      known = user(:viewer)

      assert {:error, for_known} = register(to_string(known.email), tenant: site)
      assert {:error, for_unknown} = register("unknown-#{uniq()}@example.com", tenant: site)

      assert RegistrationRefused.reason(for_known) == :closed
      assert RegistrationRefused.reason(for_unknown) == :closed
      # No "someone tried to register your address" mail either.
      assert_no_email_sent()
    end

    test "is refused when the setting cannot be read, and creates nothing" do
      site = org("closed-unavailable")
      email = "unavailable-#{uniq()}@example.com"

      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert {:error, error} = register(email, tenant: site)
        assert RegistrationRefused.reason(error) == :settings_unavailable
      end)

      assert no_account?(email)
    end

    test "goes through on another site, and on this one once it reopens" do
      closed = org("closed-reopen")
      other = org("closed-neighbour")
      close!(closed.id)

      assert [%{organization_id: other_id}] = rows(register!(tenant: other))
      assert other_id == other.id

      open!(closed.id)
      assert [%{status: :active, role: :viewer}] = rows(register!(tenant: closed))
    end

    test "closing the default site refuses a sign-up that names no site" do
      close!(default_id())

      assert {:error, error} = register("default-#{uniq()}@example.com", [])
      assert RegistrationRefused.reason(error) == :closed
    end

    test "still honours the approval switch while open" do
      site = org("closed-approval")
      settings!(site.id, %{registration_closed: false, approval_required: true})

      assert [%{status: :pending}] = rows(register!(tenant: site))
    end
  end

  describe "an account that signed up before the site closed" do
    setup do
      site = org("closed-earlier")
      applicant = register!(tenant: site)
      refute confirmed?(applicant)
      close!(site.id)
      %{site: site, applicant: applicant}
    end

    test "cannot confirm its address with the emailed link", %{applicant: applicant} do
      assert {:error, error} = confirm(applicant)
      assert RegistrationRefused.reason(error) == :closed
      refute confirmed?(applicant)
    end

    test "cannot confirm it by finishing a password reset", %{applicant: applicant} do
      before = reload(applicant).hashed_password

      assert {:error, error} = reset(applicant)
      assert RegistrationRefused.reason(error) == :closed
      refute confirmed?(applicant)
      assert reload(applicant).hashed_password == before
    end

    test "cannot confirm it, or sign in, with a magic link", %{applicant: applicant} do
      before = reload(applicant).hashed_password

      assert {:error, error} = magic_sign_in(applicant)
      assert RegistrationRefused.reason(error) == :closed
      refute confirmed?(applicant)
      assert reload(applicant).hashed_password == before
    end

    test "is judged by the site it signed up on, whichever site is open",
         %{applicant: applicant} do
      # The default site, and any other, being open decides nothing for it.
      assert {:ok, false} = RegistrationPolicy.closed(default_id())
      assert RefuseClosedConfirmation.verdict(applicant.id) == :closed
    end

    test "confirms once the site reopens", %{site: site, applicant: applicant} do
      open!(site.id)

      assert {:ok, _user} = confirm(applicant)
      assert confirmed?(applicant)
    end

    test "is refused, and keeps its link, while the setting cannot be read",
         %{site: site, applicant: applicant} do
      open!(site.id)

      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert {:error, error} = confirm(applicant)
        assert RegistrationRefused.reason(error) == :settings_unavailable
      end)

      refute confirmed?(applicant)
      assert {:ok, _user} = confirm(applicant)
    end
  end

  describe "accounts the closure does not reach" do
    test "an unconfirmed account that signed up on another site confirms" do
      closed = org("closed-reach")
      other = org("closed-reach-other")
      applicant = register!(tenant: other)
      close!(closed.id)

      assert RefuseClosedConfirmation.verdict(applicant.id) == :open
      assert {:ok, _user} = confirm(applicant)
      assert confirmed?(applicant)
    end

    test "a confirmed account resets its password and signs in by magic link" do
      site = org("closed-confirmed")
      member = register!(tenant: site)
      Ash.Seed.update!(member, %{confirmed_at: DateTime.utc_now()})
      close!(site.id)

      assert {:ok, _user} = magic_sign_in(reload(member))
      assert {:ok, _user} = reset(reload(member))
    end

    test "an account with no sign-up row is the default site's to decide" do
      # Older than ADR 0118: no membership says where it signed up, and it
      # holds its tier on the default site.
      legacy = user(:viewer, %{confirmed_at: nil})
      other = org("closed-legacy-other")
      close!(other.id)
      assert RefuseClosedConfirmation.verdict(legacy.id) == :open

      close!(default_id())
      assert RefuseClosedConfirmation.verdict(legacy.id) == :closed
    end

    test "a registration that still waits for approval is its site's to decide" do
      site = org("closed-waiting")
      settings!(site.id, %{approval_required: true})
      applicant = register!(tenant: site)
      assert [%{status: :pending}] = rows(applicant)

      settings!(site.id, %{approval_required: true, registration_closed: true})
      assert RefuseClosedConfirmation.verdict(applicant.id) == :closed
      assert {:error, error} = confirm(applicant)
      assert RegistrationRefused.reason(error) == :closed
    end

    test "a registration an admin approved is no longer the closure's" do
      site = org("closed-approved")
      applicant = user(:viewer, %{confirmed_at: nil})
      member!(applicant, site.id, :viewer, %{status: :active, created_account: true})
      close!(site.id)

      assert RefuseClosedConfirmation.verdict(applicant.id) == :open
    end

    test "a row an admin wrote is not a sign-up, so its site decides nothing" do
      site = org("closed-added")
      added = user(:viewer, %{confirmed_at: nil})
      member!(added, site.id, :editor)
      close!(site.id)

      assert RefuseClosedConfirmation.verdict(added.id) == :open
    end
  end

  describe "the site's own single sign-on, closed" do
    setup do
      site = org("closed-sso")
      domain = F.unique_domain("closed-sso")
      F.provider!(site)
      F.domain!(site, domain, verified: true)
      close!(site.id)
      %{site: site, domain: domain}
    end

    test "provisions nobody", %{site: site, domain: domain} do
      email = "new@#{domain}"

      assert {:error, :registration_closed} = Admission.admit(site.id, claims(email))
      assert no_account?(email)
    end

    test "gives an existing account no first membership here", %{site: site, domain: domain} do
      person = user(:viewer, %{email: "exists@#{domain}"})

      assert {:error, :registration_closed} =
               Admission.admit(site.id, claims(to_string(person.email)))

      assert rows(person) == []
    end

    test "signs in someone who already belongs, in any status", %{site: site, domain: domain} do
      member = user(:viewer, %{email: "member@#{domain}"})
      member!(member, site.id, :editor)
      rejected = user(:viewer, %{email: "rejected@#{domain}"})
      member!(rejected, site.id, :viewer, %{status: :rejected})

      assert {:ok, _} = Admission.admit(site.id, claims(to_string(member.email)))
      assert {:ok, _} = Admission.admit(site.id, claims(to_string(rejected.email)))
      assert [%{status: :rejected}] = rows(rejected)
    end

    test "still honours an invitation", %{site: site, domain: domain} do
      admin = user(:viewer)
      member!(admin, site.id, :admin)
      email = "invited@#{domain}"
      invitation!(site, email, admin)

      assert {:ok, invited} = Admission.admit(site.id, claims(email))
      assert [%{role: :editor, status: :active}] = rows(invited)
    end

    test "is refused when the setting cannot be read", %{site: site, domain: domain} do
      KilnCMS.OrgSettings.with_actor(nil, fn ->
        assert {:error, :registration_settings_unavailable} =
                 Admission.admit(site.id, claims("unreadable@#{domain}"))
      end)
    end

    test "says why in the log, and nothing an outsider could use on the page" do
      assert Admission.describe_refusal(:registration_closed) =~ "closed registration"
    end
  end

  describe "the other ways onto a closed site" do
    test "a paid membership gives nobody a first membership, and a member may still pay" do
      site = org("closed-paid")

      tier =
        KilnCMS.Billing.create_tier!(
          %{
            name: "Supporter",
            slug: "supporter-#{uniq()}",
            audience: hd(KilnCMS.CMS.Audiences.gated()),
            provider_price_id: "price_#{uniq()}"
          },
          authorize?: false,
          tenant: site.id
        )

      start = fn person ->
        KilnCMS.Billing.start_membership(%{user_id: person.id, tier_id: tier.id},
          actor: person,
          tenant: site.id
        )
      end

      close!(site.id)
      outsider = user(:viewer)
      member = user(:viewer)
      member!(member, site.id, :viewer)

      assert {:error, error} = start.(outsider)
      assert RegistrationRefused.reason(error) == :closed
      assert rows(outsider) == []

      assert {:ok, _membership} = start.(member)
    end

    test "a registration the expiry turned away does not go back on the waiting list" do
      site = org("closed-requeue")
      applicant = user(:viewer, %{confirmed_at: nil})
      row = member!(applicant, site.id, :viewer, %{status: :pending, self_registered: true})

      {:ok, expired} =
        Accounts.expire_registration(row, actor: Accounts.Registrations.system())

      # Confirmed since, through a door the closure leaves open.
      applicant = Ash.Seed.update!(applicant, %{confirmed_at: DateTime.utc_now()})
      close!(site.id)

      assert {:error, error} = Accounts.Registrations.requeue_own(expired, applicant)
      assert RegistrationRefused.reason(error) == :closed
      assert [%{status: :rejected}] = rows(applicant)

      open!(site.id)
      assert {:ok, %{status: :pending}} = Accounts.Registrations.requeue_own(expired, applicant)
    end

    test "a new confirmation link is not mailed to an applicant who could not use it" do
      site = org("closed-resend")
      # Waiting for approval: the registrations a resend is offered to.
      settings!(site.id, %{approval_required: true})
      applicant = register!(tenant: site)
      KilnCMS.DataCase.drain_oban()
      flush_mail()
      settings!(site.id, %{approval_required: true, registration_closed: true})

      assert {:error, :closed} = Accounts.ConfirmationResend.request(applicant, site)
      KilnCMS.DataCase.drain_oban()
      assert_no_email_sent()
    end
  end
end
