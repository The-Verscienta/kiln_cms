defmodule KilnCMS.ReleaseResetSecondFactorTest do
  @moduledoc """
  `KilnCMS.Release.reset_second_factor/2` (#3844): the reset done on the
  server, the only way to reset a platform admin's two-step sign-in. As the
  `:release_second_factor_reset` system actor it resets the account, records
  `second_factor_reset` with `via: release` in the site's and the instance
  log, mails the owner and tells every platform admin. No person can run its
  action, and the system actor can run nothing else
  (`KilnCMS.SystemActorScopeTest` holds that for every action).

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`).
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureIO

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Passkey
  alias KilnCMS.Accounts.User
  alias KilnCMS.Mail
  alias KilnCMS.Mail.DeliveryWorker
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Release
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.SecurityAlerts
  alias KilnCMS.TwoFactorFixtures

  @moduletag :capture_log

  @owner_subject "Two-step sign-in was reset on your"

  setup do
    SecurityAlerts.enable()
    :ok
  end

  # --- fixtures --------------------------------------------------------------

  defp user!(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "rel-reset-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  # An account with an authenticator app, recovery codes and a passkey.
  defp locked_out!(attrs) do
    {person, _secret} = TwoFactorFixtures.enabled_user(attrs)
    {person, _codes} = TwoFactorFixtures.with_recovery_codes(person)

    Ash.Seed.seed!(Passkey, %{
      user_id: person.id,
      name: "Laptop",
      credential_id: "rel-reset-#{System.unique_integer([:positive])}",
      public_key: :erlang.term_to_binary(%{stub: :cose_key}),
      sign_count: 0
    })

    person
  end

  defp run(email_or_id, opts \\ [], serving? \\ true) do
    test = self()

    out =
      capture_io(fn ->
        send(test, {:result, Release.run_reset_second_factor(email_or_id, opts, serving?)})
      end)

    assert_received {:result, result}
    {result, out}
  end

  defp row(user), do: Accounts.get_user!(user.id, authorize?: false)
  defp passkeys(user), do: Accounts.list_passkeys!(user.id, authorize?: false)

  defp untouched?(user) do
    row = row(user)
    not is_nil(row.totp_confirmed_at) and row.totp_recovery_hashes != [] and passkeys(user) != []
  end

  defp results(%{results: results}), do: results
  defp results(list), do: list

  defp events(org_id \\ Accounts.default_org_id()) do
    [authorize?: false, tenant: org_id, page: [limit: 200]]
    |> Security.list_events!()
    |> results()
    |> Enum.filter(&(&1.type == :second_factor_reset))
  end

  defp instance_events do
    [authorize?: false, page: [limit: 200]]
    |> Security.list_instance_events!()
    |> results()
    |> Enum.filter(&(&1.type == :second_factor_reset))
  end

  defp platform_notices,
    do: Enum.filter(SecurityAlerts.dispatches(), &(&1["channel"] == "platform_notice"))

  defp owner_mails(user) do
    address = to_string(user.email)

    for %{args: %{"to" => [_name, ^address]} = args} <- all_enqueued(worker: DeliveryWorker),
        {:ok, mail} = Mail.open_args(args),
        String.starts_with?(mail.subject, @owner_subject),
        do: mail
  end

  defp notice_mails do
    for %{args: args} <- all_enqueued(worker: DeliveryWorker),
        {:ok, mail} = Mail.open_args(args),
        mail.subject == "A two-step sign-in was reset on the server",
        do: mail
  end

  defp jwt(user) do
    {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
    {:ok, %{"jti" => jti}} = AshAuthentication.Jwt.peek(token)
    jti
  end

  defp revoked?(jti),
    do: AshAuthentication.TokenResource.Actions.jti_revoked?(KilnCMS.Accounts.Token, jti)

  # --- the reset -------------------------------------------------------------

  describe "a platform admin's account" do
    test "is reset by its email address: factors gone, sessions ended" do
      target = locked_out!(role: :admin)
      _other = user!(:admin)
      jti = jwt(target)

      assert {{:ok, counts}, out} = run(to_string(target.email))
      assert counts == %{"totp" => 1, "recovery_codes" => 10, "passkeys" => 1}
      assert out =~ "Reset the two-step sign-in of #{target.email}"

      row = row(target)
      assert is_nil(row.totp_confirmed_at)
      assert row.totp_recovery_hashes == []
      assert passkeys(target) == []
      assert revoked?(jti)
    end

    test "is reset by its id" do
      target = locked_out!(role: :admin)

      assert {{:ok, _counts}, _out} = run(target.id)
      assert passkeys(target) == []
    end

    test "with a temporary platform grant is reset too" do
      target =
        locked_out!(
          role: :editor,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        )

      assert {{:ok, _counts}, _out} = run(to_string(target.email))
      assert passkeys(target) == []
    end

    test "on an installation with one platform admin, that admin's own" do
      target = locked_out!(role: :admin)
      assert [_only] = Accounts.Scoping.platform_admins()

      assert {{:ok, _counts}, _out} = run(to_string(target.email))
      assert is_nil(row(target).totp_confirmed_at)
      assert [_notice] = platform_notices()
    end
  end

  describe "the record" do
    test "second_factor_reset in the site's and the instance log, via release, no actor" do
      target = locked_out!(role: :admin)

      assert {{:ok, _counts}, _out} = run(to_string(target.email))

      metadata = %{"totp" => 1, "recovery_codes" => 10, "passkeys" => 1, "via" => "release"}

      assert [event] = events()
      assert is_nil(event.actor_id)
      assert event.target_type == "user"
      assert event.target_id == target.id
      assert event.metadata == metadata

      assert [instance] = instance_events()
      assert is_nil(instance.actor_id)
      assert instance.target_id == target.id
      assert instance.metadata == metadata
    end

    test "in the log of every site the account belongs to, and no other site's" do
      member_site = KilnCMS.OrgFixtures.org("rel-reset-member")
      other_site = KilnCMS.OrgFixtures.org("rel-reset-other")
      target = locked_out!(role: :admin)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: target.id,
        organization_id: member_site.id,
        role: :viewer
      })

      assert {{:ok, _counts}, _out} = run(to_string(target.email))
      assert [event] = events(member_site.id)
      assert event.metadata["via"] == "release"
      assert events(other_site.id) == []
      # A member of some site is not a legacy member of the default one.
      assert events() == []
      assert [_instance] = instance_events()
    end

    test "not in the log of a site where the account only applied, and was turned away" do
      applied = KilnCMS.OrgFixtures.org("rel-reset-rejected")
      member_site = KilnCMS.OrgFixtures.org("rel-reset-active")
      target = locked_out!(role: :editor)

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: target.id,
        organization_id: member_site.id,
        role: :viewer
      })

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: target.id,
        organization_id: applied.id,
        role: :viewer,
        status: :rejected
      })

      assert {{:ok, _counts}, _out} = run(to_string(target.email))
      assert [_event] = events(member_site.id)
      assert events(applied.id) == []
    end

    test "the security log labels it as done on the server" do
      target = locked_out!(role: :editor)
      assert {{:ok, _counts}, _out} = run(to_string(target.email))

      assert [event] = events()
      assert KilnCMSWeb.SecurityLog.event_label(event) == "Two-step sign-in reset on the server"

      assert KilnCMSWeb.SecurityLog.event_label(%{
               event
               | metadata: Map.delete(event.metadata, "via")
             }) ==
               "Two-step sign-in reset by an admin"
    end

    test "raises the site's two_factor_disabled alert, saying it was on the server" do
      target = locked_out!(role: :editor)

      assert {{:ok, _counts}, _out} = run(to_string(target.email))

      org_id = Accounts.default_org_id()

      assert [dispatch] =
               Enum.filter(
                 SecurityAlerts.dispatches(),
                 &(&1["kind"] == "two_factor_disabled" and &1["org_id"] == org_id)
               )

      assert dispatch["channel"] == "site"

      details = %{
        "kind" => "two_factor_disabled",
        "event_type" => "second_factor_reset",
        "via" => "release"
      }

      assert KilnCMS.Security.AlertText.headline(details) ==
               "Someone's two-step sign-in was reset on the server"
    end

    test "mails the owner once, saying it was done on the server" do
      target = locked_out!(role: :admin)

      assert {{:ok, _counts}, _out} = run(to_string(target.email))

      assert [mail] = owner_mails(target)
      assert mail.html_body =~ "reset on the server"
      assert mail.html_body =~ "Every platform administrator"
      assert mail.html_body =~ "When you next sign in"
      refute mail.html_body =~ "If this was you"
      refute mail.html_body =~ "unrecognized browser"
    end

    test "tells every platform admin by email and in the bell, naming the account" do
      target = locked_out!(role: :admin)
      other = user!(:admin)

      temporary =
        user!(:editor, %{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      editor = user!(:editor)

      assert {{:ok, _counts}, _out} = run(to_string(target.email))

      assert [notice] = platform_notices()

      assert notice["notice"] == %{
               "change" => "second_factor_reset_from_server",
               "user_id" => target.id
             }

      SecurityAlerts.deliver()

      told = [target, other, temporary]

      bells = Notification |> Repo.all() |> Enum.filter(&(&1.event == :security_notice))
      assert MapSet.new(bells, & &1.user_id) == MapSet.new(told, & &1.id)

      bell = hd(bells)

      assert KilnCMSWeb.NotificationText.headline(bell) ==
               "A two-step sign-in was reset on the server"

      assert KilnCMSWeb.NotificationText.excerpt(bell) ==
               "An account's two-step sign-in was reset on the server"

      assert KilnCMS.Notifications.Link.editor_path(bell) == "/editor/instance-security-log"

      mails = notice_mails()

      assert mails |> Enum.flat_map(& &1.to) |> Enum.map(&elem(&1, 1)) |> Enum.sort() ==
               told |> Enum.map(&to_string(&1.email)) |> Enum.sort()

      refute Enum.any?(mails, fn mail ->
               Enum.any?(mail.to, &(elem(&1, 1) == to_string(editor.email)))
             end)

      mail = hd(mails)
      assert mail.html_body =~ "the account #{target.email}"
      assert mail.html_body =~ "KilnCMS.Release.reset_second_factor"
      assert mail.html_body =~ "/editor/instance-security-log"
    end

    test "a member who is no admin is reset the same way" do
      target = locked_out!(role: :editor)

      assert {{:ok, _counts}, _out} = run(to_string(target.email))
      assert passkeys(target) == []
      assert [_notice] = platform_notices()
    end
  end

  # --- refusals --------------------------------------------------------------

  describe "refuses" do
    test "under eval, before anything is read" do
      target = locked_out!(role: :admin)

      assert {{:error, message}, out} = run(to_string(target.email), [], false)
      assert message =~ "bin/kiln_cms rpc"
      assert out =~ "bin/kiln_cms rpc"
      assert untouched?(target)
    end

    test "an address or id with no account" do
      assert {{:error, message}, _out} = run("nobody@example.com")
      assert message =~ "No account"

      assert {{:error, _message}, _out} = run(Ecto.UUID.generate())
    end

    test "an option it does not take" do
      target = locked_out!(role: :admin)

      assert {{:error, message}, _out} = run(to_string(target.email), org: "acme")
      assert message =~ "Unknown option"
      assert untouched?(target)
    end

    test "an erased account" do
      target = locked_out!(role: :admin) |> Ash.Seed.update!(%{anonymized_at: DateTime.utc_now()})

      assert {{:error, message}, _out} = run(target.id)
      assert message =~ "erased"
      assert passkeys(target) != []
      assert platform_notices() == []
    end

    test "an account with nothing to reset: no event, no notice, no mail" do
      target = user!(:admin)

      assert {{:error, message}, _out} = run(to_string(target.email))
      assert message =~ "no second factor to reset"
      assert events() == []
      assert instance_events() == []
      assert platform_notices() == []
      assert owner_mails(target) == []
    end
  end

  describe "the action it runs" do
    test "is refused to every person, a standing platform admin included" do
      target = locked_out!(role: :admin)
      {admin, _secret} = TwoFactorFixtures.enabled_user(role: :admin)

      for actor <- [admin, user!(:editor), target, nil] do
        assert {:error, _error} =
                 Accounts.reset_second_factor_from_server(target,
                   actor: actor,
                   context: TwoFactorFixtures.verified_now(%{})
                 )
      end

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.reset_second_factor_from_server(target, actor: admin)

      assert untouched?(target)
    end

    test "is refused to every other system actor" do
      target = locked_out!(role: :admin)

      for subsystem <- [:operator, :second_factor_reset, :accounts, :registrations] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.reset_second_factor_from_server(target,
                   actor: SystemActor.new(subsystem)
                 )
      end

      assert untouched?(target)
    end

    test "the release actor may not run the console's reset" do
      target = locked_out!(role: :editor)

      assert {:error, _error} =
               Accounts.reset_second_factor(target, %{},
                 actor: SystemActor.new(:release_second_factor_reset),
                 context: %{KilnCMS.Security.Recorder.tenant_key() => Accounts.default_org_id()}
               )

      assert untouched?(target)
    end
  end
end
