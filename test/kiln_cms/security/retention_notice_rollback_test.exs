defmodule KilnCMS.Security.RetentionNoticeRollbackTest do
  @moduledoc """
  Shortening a site's security log retention fails closed: when its notice
  cannot be written, the save rolls back, its `security_log_retention_changed`
  event with it, and the window stays as it was. Lengthening it writes no
  notice, so it still saves.

  The notice is made to fail by a trigger on `security_alert_dispatches` that
  refuses a site `notice` row. Nothing else in the save can be told to fail
  there.

  Tagged `:table_lock` and **excluded from the normal run**, like
  `KilnCMS.Security.PlatformNoticeRollbackTest`: `CREATE TRIGGER` locks
  `security_alert_dispatches` until the sandbox transaction rolls back, and
  every other connection's alert claim queues behind it. CI runs it in its
  own pass (`mix test --only table_lock`). The trigger rolls back with the
  sandbox.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Repo
  alias KilnCMS.Security

  @moduletag :table_lock
  @moduletag :capture_log

  setup do
    Repo.query!("""
    CREATE FUNCTION pg_temp.refuse_site_notice() RETURNS trigger AS $$
    BEGIN
      IF NEW.channel = 'notice' THEN
        RAISE EXCEPTION 'notice refused by the test';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_site_notice BEFORE INSERT ON security_alert_dispatches
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_site_notice()
    """)

    o = org("retnotice-rollback")

    admin =
      KilnCMS.PostureFixtures.member!(
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "retnotice-rollback-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        }),
        o,
        :admin
      )

    %{org: o, admin: admin}
  end

  defp events(o) do
    # authorize?: false — reading the log back in a test.
    Security.list_events!(tenant: o.id, authorize?: false)
    |> Enum.filter(&(&1.type == :security_log_retention_changed))
  end

  test "a notice that cannot be written rolls back the save and its event", ctx do
    assert {:error, error} = Security.set_retention_days(90, actor: ctx.admin, tenant: ctx.org.id)
    assert Exception.message(error) =~ "notice refused by the test"

    assert Security.retention_days(ctx.org.id) == 365
    assert events(ctx.org) == []
  end

  test "lengthening writes no notice, so it still saves", ctx do
    assert {:ok, _} = Security.set_retention_days(400, actor: ctx.admin, tenant: ctx.org.id)
    assert Security.retention_days(ctx.org.id) == 400
    assert [%{metadata: %{"change" => "raised"}}] = events(ctx.org)
  end
end
