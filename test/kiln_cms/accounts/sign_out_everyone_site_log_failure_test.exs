defmodule KilnCMS.Accounts.SignOutEveryoneSiteLogFailureTest do
  @moduledoc """
  "Sign out everyone on every site" writes each site's log entry after it
  commits, one best-effort write per site (#3487): a site whose entry cannot
  be written loses only that entry. The sign-out stands, the instance event
  and the platform notice are there, every other site gets its entry, and
  the failure is logged and counted on `[:kiln_cms, :security,
  :event_failed]`. Eviction has already gone out when it fails.

  One site's entry is made to fail by a trigger on `security_events` that
  refuses that site's `all_sessions_revoked_by_platform` row.

  Tagged `:table_lock` and **excluded from the normal run**: `CREATE TRIGGER`
  locks `security_events` until the sandbox transaction rolls back, and
  every other connection's audit write queues behind it (see
  `test/test_helper.exs`). CI runs it in its own pass
  (`mix test --only table_lock`). The trigger rolls back with the sandbox.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.SignOutEveryone
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.User
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :table_lock
  @moduletag :capture_log

  setup do
    refused = org("soe-log-refused")
    kept = org("soe-log-kept")

    Repo.query!("""
    CREATE FUNCTION pg_temp.refuse_site_entry() RETURNS trigger AS $$
    BEGIN
      IF NEW.type = 'all_sessions_revoked_by_platform'
         AND NEW.org_id = '#{refused.id}'::uuid THEN
        RAISE EXCEPTION 'site entry refused by the test';
      END IF;
      RETURN NEW;
    END
    $$ LANGUAGE plpgsql
    """)

    Repo.query!("""
    CREATE TRIGGER refuse_site_entry BEFORE INSERT ON security_events
    FOR EACH ROW EXECUTE FUNCTION pg_temp.refuse_site_entry()
    """)

    platform =
      Ash.Seed.seed!(User, %{
        email: "soe-log-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("soe-log-failure-123"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    sessions = for site <- [refused, kept], do: session!(site)

    %{refused: refused, kept: kept, platform: platform, sessions: sessions}
  end

  defp session!(site) do
    Ash.Seed.seed!(Token, %{
      jti: "soe-log-#{System.unique_integer([:positive])}",
      subject: "user?id=#{Ecto.UUID.generate()}",
      purpose: "user",
      org_id: site.id,
      expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
    })
  end

  # authorize?: false — reading the logs back in a test.
  defp site_events(site) do
    Security.list_events!(authorize?: false, tenant: site.id, page: [limit: 100]).results
    |> Enum.filter(&(&1.type == :all_sessions_revoked_by_platform))
  end

  test "costs only that site's entry, after the eviction went out", ctx do
    test = self()
    handler = "soe-site-log-failure-#{System.unique_integer([:positive])}"

    for session <- ctx.sessions do
      Phoenix.PubSub.subscribe(KilnCMS.PubSub, SessionEviction.session_topic(session.jti))
    end

    # Runs where the write failed, which is this process under test: by then
    # every eviction message must already be here.
    :telemetry.attach(
      handler,
      [:kiln_cms, :security, :event_failed],
      fn _event, measurements, metadata, _config ->
        {:messages, messages} = Process.info(self(), :messages)
        evicted = for {:session_revoked, jti} <- messages, do: jti
        send(test, {:event_failed, measurements, metadata, evicted})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    log =
      capture_log(fn ->
        assert {:ok, 2} =
                 Accounts.sign_out_everyone_on_every_site(
                   %{confirmation: SignOutEveryone.phrase(), except_session_jti: nil},
                   actor: ctx.platform
                 )
      end)

    assert log =~ "security event all_sessions_revoked_by_platform not recorded"
    assert log =~ "site entry refused by the test"

    assert_receive {:event_failed, %{count: 1}, %{type: :all_sessions_revoked_by_platform},
                    evicted}

    assert Enum.sort(evicted) == ctx.sessions |> Enum.map(& &1.jti) |> Enum.sort()

    assert site_events(ctx.refused) == []
    assert [%{metadata: %{"count" => "1"}}] = site_events(ctx.kept)

    # The sign-out stands, with its record and its notice.
    for session <- ctx.sessions do
      assert Repo.reload!(session).purpose == "revocation"
    end

    # authorize?: false — reading the instance log back in a test.
    assert [_event] =
             Security.list_instance_events!(authorize?: false)
             |> Enum.filter(&(&1.type == :all_sessions_revoked_everywhere))

    assert [%{"channel" => "platform_notice"}] = SecurityAlerts.dispatches()
  end
end
