defmodule KilnCMS.Security.RetentionTest do
  @moduledoc """
  The security log retention setting and its daily prune worker (#2241): the
  per-org window (default 365, 0 = forever, otherwise at least the floor of
  90), who may change it, and that the worker prunes per org, only past the
  window and never inside the floor, and is scheduled.

  The floor's operator setting, and the notices a shortened window raises,
  are in `KilnCMS.Security.RetentionNoticeTest` (`async: false`).
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS.SiteSecurityLog

  alias KilnCMS.Security
  alias KilnCMS.Security.Event
  alias KilnCMS.Security.PruneWorker

  @moduletag :capture_log

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "ret-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  # A site admin by membership, not a platform admin.
  defp member_admin(o) do
    KilnCMS.PostureFixtures.member!(user(:viewer), o, :admin)
  end

  defp seed_at(org_id, days_ago) do
    Ash.Seed.seed!(Event, %{
      org_id: org_id,
      type: :sign_in,
      inserted_at: DateTime.add(DateTime.utc_now(), -days_ago * 86_400, :second)
    })
  end

  defp count(org_id),
    do: Event |> Ash.read!(authorize?: false, tenant: org_id) |> length()

  describe "retention_days/1 and set_retention_days/2" do
    test "defaults to 365 with no row" do
      assert Security.retention_days(org("ret-default").id) == 365
    end

    test "an admin sets it, per org" do
      a = org("ret-a")
      b = org("ret-b")
      admin = user(:admin)

      assert {:ok, _} = Security.set_retention_days(120, actor: admin, tenant: a.id)
      assert {:ok, _} = Security.set_retention_days(0, actor: admin, tenant: a.id)
      assert Security.retention_days(a.id) == 0
      assert Security.retention_days(b.id) == 365

      assert {:ok, _} = Security.set_retention_days(90, actor: admin, tenant: a.id)
      assert Security.retention_days(a.id) == 90
    end

    test "refused for an editor, a viewer and anonymous; the value is unchanged" do
      o = org("ret-refused")

      for actor <- [user(:editor), user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.set_retention_days(120, actor: actor, tenant: o.id)
      end

      assert Security.retention_days(o.id) == 365
    end

    test "rejects negative, non-integer and absurd values" do
      o = org("ret-invalid")
      admin = user(:admin)

      for bad <- [-1, 1, 89, "abc", 1.5, SiteSecurityLog.max_days() + 1] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Security.set_retention_days(bad, actor: admin, tenant: o.id)
      end
    end

    test "an unreadable setting keeps everything (fails closed to 0)" do
      o = org("ret-closed")
      Security.set_retention_days(100, actor: user(:admin), tenant: o.id)

      assert KilnCMS.OrgSettings.with_actor(nil, fn -> Security.retention_days(o.id) end) == 0
    end
  end

  describe "the floor" do
    test "a site's own admin cannot save below it; 0 and the floor and above save" do
      o = org("ret-floor-member")
      admin = member_admin(o)

      for bad <- [1, 89] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 Security.set_retention_days(bad, actor: admin, tenant: o.id)

        assert Exception.message(error) =~ "at least 90 days"
      end

      assert Security.retention_days(o.id) == 365

      for good <- [0, 90, 400] do
        assert {:ok, row} = Security.set_retention_days(good, actor: admin, tenant: o.id)
        assert row.security_log_retention_days == good
        assert Security.retention_days(o.id) == good
      end
    end

    test "a platform admin is refused too, standing or by a temporary grant" do
      o = org("ret-floor-platform")

      temporary =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "ret-grant-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer,
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 3600, :second)
        })

      for actor <- [user(:admin), temporary] do
        # The actor is allowed to write the row at all: a valid value saves.
        assert {:ok, _} = Security.set_retention_days(120, actor: actor, tenant: o.id)

        assert {:error, %Ash.Error.Invalid{}} =
                 Security.set_retention_days(1, actor: actor, tenant: o.id)
      end

      assert Security.retention_days(o.id) == 120
    end

    test "a write with no actor and no authorization is refused below it as well" do
      o = org("ret-floor-server")

      # authorize?: false — the floor is a validation, not a policy: it holds
      # for a write that skips the policies.
      assert {:error, %Ash.Error.Invalid{}} =
               KilnCMS.CMS.save_site_security_log(%{security_log_retention_days: 7},
                 tenant: o.id,
                 authorize?: false
               )

      assert Security.retention_days(o.id) == 365
    end

    test "a row stored below the floor reads as the floor" do
      o = org("ret-floor-stored")
      Ash.Seed.seed!(SiteSecurityLog, %{org_id: o.id, security_log_retention_days: 1})

      assert Security.retention_days(o.id) == 90
      assert Security.stored_retention_days(o.id) == 1
    end

    test "the prune worker keeps everything inside it, whatever the row says" do
      o = org("ret-floor-prune")
      Ash.Seed.seed!(SiteSecurityLog, %{org_id: o.id, security_log_retention_days: 1})

      seed_at(o.id, 400)
      seed_at(o.id, 100)
      kept = [seed_at(o.id, 60), seed_at(o.id, 5)]

      assert :ok = Oban.Testing.perform_job(PruneWorker, %{}, repo: KilnCMS.Repo)

      # authorize?: false — reading the log back in a test.
      left = Event |> Ash.read!(authorize?: false, tenant: o.id) |> Enum.map(& &1.id)
      assert Enum.sort(left) == Enum.sort(Enum.map(kept, & &1.id))
    end
  end

  describe "PruneWorker" do
    test "prunes each org to its own window, only past it, and honours 0" do
      short = org("ret-short")
      forever = org("ret-forever")
      default = org("ret-default-window")
      admin = user(:admin)

      # A row stored below the floor: pruned at 90.
      Ash.Seed.seed!(SiteSecurityLog, %{org_id: short.id, security_log_retention_days: 30})
      {:ok, _} = Security.set_retention_days(0, actor: admin, tenant: forever.id)

      for o <- [short, forever, default] do
        seed_at(o.id, 400)
        seed_at(o.id, 100)
        seed_at(o.id, 60)
        seed_at(o.id, 5)
      end

      assert :ok = Oban.Testing.perform_job(PruneWorker, %{}, repo: KilnCMS.Repo)

      # 30 stored, 90 by the floor: the 60- and 5-day rows survive. 0: nothing
      # is deleted. No row: 365 days, so only the 400-day row goes. Saving the
      # window is itself audited (`security_log_retention_changed`), a fresh
      # event that survives too.
      assert count(short.id) == 2
      assert count(forever.id) == 4 + 1
      assert count(default.id) == 3
    end

    test "fails loudly when the prune grant is gone" do
      o = org("ret-grant")
      seed_at(o.id, 400)

      # Every log is attempted (#2541), then the job raises naming the failed
      # ones, the instance log among them.
      error =
        assert_raise RuntimeError, fn ->
          Security.with_actor(nil, fn -> PruneWorker.perform(%Oban.Job{}) end)
        end

      assert error.message =~ "security log prune failed"
      assert error.message =~ ":instance"
      assert error.message =~ o.id
      assert count(o.id) == 1
    end

    test "is registered on the crontab" do
      cron = Keyword.fetch!(KilnCMS.Application.oban_config(), :plugins)
      assert {Oban.Plugins.Cron, opts} = List.keyfind(cron, Oban.Plugins.Cron, 0)
      assert List.keymember?(opts[:crontab], PruneWorker, 1)
    end
  end
end
