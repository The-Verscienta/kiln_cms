defmodule KilnCMS.Accounts.SignOutEveryoneNoticeRollbackTest do
  @moduledoc """
  "Sign out everyone on every site" fails closed on its platform notice
  (#3487): when the notice cannot be written, nobody is signed out, the
  instance security log records nothing, no site's log gets an entry, no
  open page is sent to sign-in, and the page says why.

  The notice is made to fail by a trigger on `security_alert_dispatches`
  that refuses a platform notice naming this change, and only that one.

  Tagged `:table_lock` and **excluded from the normal run**: `CREATE TRIGGER`
  locks `security_alert_dispatches` until the sandbox transaction rolls back,
  and every other connection's alert claim queues behind it (see
  `test/test_helper.exs`). CI runs it in its own pass
  (`mix test --only table_lock`). The trigger rolls back with the sandbox.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.SignOutNotAnnounced
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.SignOutEveryone
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :table_lock
  @moduletag :capture_log

  @password "soe-notice-rollback-123"

  setup do
    Repo.query!("""
    CREATE FUNCTION pg_temp.refuse_sign_out_notice() RETURNS trigger AS $$
    BEGIN
      IF NEW.channel = 'platform_notice'
         AND NEW.notice->>'change' = 'all_sessions_revoked_everywhere' THEN
        RAISE EXCEPTION 'sign-out notice refused by the test';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_sign_out_notice BEFORE INSERT ON security_alert_dispatches
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_sign_out_notice()
    """)

    site = org("soe-notice-rollback")
    platform = user(:admin)
    victim = user(:editor)

    session =
      Ash.Seed.seed!(Token, %{
        jti: "soe-notice-rollback-#{System.unique_integer([:positive])}",
        subject: "user?id=#{victim.id}",
        purpose: "user",
        org_id: site.id,
        expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
      })

    %{site: site, platform: platform, session: session}
  end

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "soe-notice-rollback-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp live?(jti),
    do: Repo.one!(from(t in Token, where: t.jti == ^jti)).purpose != "revocation"

  # authorize?: false — reading the logs back in a test.
  defp instance_events do
    Security.list_instance_events!(authorize?: false)
    |> Enum.filter(&(&1.type == :all_sessions_revoked_everywhere))
  end

  defp site_events(site) do
    Security.list_events!(authorize?: false, tenant: site.id, page: [limit: 100]).results
    |> Enum.filter(&(&1.type == :all_sessions_revoked_by_platform))
  end

  test "a notice that cannot be written signs nobody out and records nothing", ctx do
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, SessionEviction.session_topic(ctx.session.jti))

    log =
      capture_log(fn ->
        assert {:error, error} =
                 Accounts.sign_out_everyone_on_every_site(
                   %{confirmation: SignOutEveryone.phrase(), except_session_jti: nil},
                   actor: ctx.platform
                 )

        errors = error |> Ash.Error.to_error_class() |> Map.get(:errors, [])
        assert Enum.any?(errors, &match?(%SignOutNotAnnounced{}, &1))
      end)

    assert log =~ "the platform notice could not be written"
    assert log =~ "sign-out notice refused by the test"

    assert live?(ctx.session.jti)
    assert instance_events() == []
    assert site_events(ctx.site) == []
    assert SecurityAlerts.dispatches() == []
    refute_receive {:session_revoked, _}
  end

  test "the page says nobody was signed out, and why", %{conn: conn} = ctx do
    {:ok, lv, _html} =
      conn
      |> org_conn(ctx.site)
      |> log_in(ctx.platform)
      |> live(~p"/editor/sessions")

    html =
      render_submit(lv, "sign_out_everyone", %{
        "sign_out_everyone" => %{
          "confirmation" => SignOutEveryone.phrase(),
          "keep_me" => "true"
        }
      })

    assert html =~ "Nobody was signed out: the platform admins could not be sent a notice."
    refute html =~ "Signed out"
    assert live?(ctx.session.jti)
    assert instance_events() == []
  end

  defp log_in(conn, user) do
    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => @password},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end
end
