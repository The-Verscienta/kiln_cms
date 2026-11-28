defmodule KilnCMS.Security.AlertDispatchOperatorTest do
  @moduledoc """
  The `:operator` system actor's two grants on `KilnCMS.Security.AlertDispatch`
  (#3509), for the pre-rollback drain: the `:undelivered_platform_notices`
  read, and `:deliver_alert` on a pending platform notice under a day old
  that is not marked failed. Everyone else is refused both, and the operator
  is refused every other row, read and action.

  `async: false`: alerts are turned on (`KilnCMS.Test.SecurityAlerts.enable/0`,
  an `Application.put_env`).
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.SystemActor
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log

  setup do
    SecurityAlerts.enable()
    %{platform: user(:admin)}
  end

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "alert-operator-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp operator, do: SystemActor.new(:operator)

  # The row as the triggers' worker loads it. authorize?: false — nobody but
  # the drain may read a row, and these tests need rows the drain's read
  # does not return.
  defp dispatch!(id), do: Security.list_alert_dispatches!(authorize?: false) |> find(id)

  defp find(rows, id), do: Enum.find(rows, &(&1.id == id)) || flunk("no dispatch #{id}")

  defp refused_actors do
    [
      {"a platform admin", user(:admin)},
      {"an editor", user(:editor)},
      {"a viewer", user(:viewer)},
      {"no actor", nil},
      {"the :security_alerts system actor", SystemActor.new(:security_alerts)},
      {"the :security system actor", SystemActor.new(:security)}
    ]
  end

  describe "the undelivered platform notices read" do
    test "the operator reads every pending platform notice, oldest first, and nothing else" do
      first = SecurityAlerts.platform_notice!("platform_kind_disabled")
      second = SecurityAlerts.platform_notice!("all_sessions_revoked_everywhere")
      old = SecurityAlerts.platform_notice!()
      SecurityAlerts.backdate!(old, "25 hours")
      failed = SecurityAlerts.platform_notice!()
      SecurityAlerts.mark_failed!(failed)

      delivered = SecurityAlerts.platform_notice!()

      Repo.query!(
        "UPDATE security_alert_dispatches SET alert_sent_at = now() WHERE id = $1::text::uuid",
        [delivered]
      )

      for channel <- ~w(site platform notice), do: SecurityAlerts.insert_dispatch!(channel)

      assert {:ok, rows} =
               Security.list_undelivered_platform_notices(
                 actor: operator(),
                 authorize_with: :error
               )

      # Too old and failed rows too: the drain reports them.
      assert Enum.map(rows, & &1.id) == [old, first, second, failed]
      assert Enum.all?(rows, &(&1.channel == :platform_notice))
    end

    test "everyone else is refused" do
      SecurityAlerts.platform_notice!()

      for {who, actor} <- refused_actors() do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_undelivered_platform_notices(
                   actor: actor,
                   authorize_with: :error
                 ),
               "#{who} read the undelivered platform notices"
      end
    end

    test "the operator is refused the plain read" do
      SecurityAlerts.platform_notice!()

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.list_alert_dispatches(actor: operator(), authorize_with: :error)
    end
  end

  describe "delivering an alert" do
    test "the operator delivers a pending platform notice, of either change", ctx do
      for change <- ~w(platform_kind_disabled all_sessions_revoked_everywhere) do
        id = SecurityAlerts.platform_notice!(change)

        [notice] =
          Security.list_undelivered_platform_notices!(actor: operator())
          |> Enum.filter(&(&1.id == id))

        assert {:ok, delivered} = Security.deliver_alert_dispatch(notice, actor: operator())
        assert %DateTime{} = delivered.alert_sent_at
      end

      assert Notification |> Repo.all() |> Enum.map(& &1.user_id) ==
               [ctx.platform.id, ctx.platform.id]
    end

    test "everyone else is refused a pending platform notice" do
      notice = dispatch!(SecurityAlerts.platform_notice!())

      for {who, actor} <- refused_actors() do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.deliver_alert_dispatch(notice, actor: actor),
               "#{who} delivered a platform notice"
      end

      assert Repo.all(Notification) == []
      assert [%{"alert_sent_at" => nil}] = SecurityAlerts.dispatches()
    end

    test "the operator is refused a site alert, a platform alert and a site notice" do
      for channel <- ~w(site platform notice) do
        row = dispatch!(SecurityAlerts.insert_dispatch!(channel))

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.deliver_alert_dispatch(row, actor: operator()),
               "the operator delivered a #{channel} row"
      end

      assert Repo.all(Notification) == []
      assert Enum.all?(SecurityAlerts.dispatches(), &is_nil(&1["alert_sent_at"]))
    end

    test "the operator is refused a platform notice marked failed" do
      id = SecurityAlerts.platform_notice!()
      SecurityAlerts.mark_failed!(id)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.deliver_alert_dispatch(dispatch!(id), actor: operator())

      assert Repo.all(Notification) == []
    end

    test "the operator is refused a platform notice raised over a day ago" do
      id = SecurityAlerts.platform_notice!()
      SecurityAlerts.backdate!(id, "25 hours")

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.deliver_alert_dispatch(dispatch!(id), actor: operator())

      assert Repo.all(Notification) == []
    end
  end

  describe "the other actions" do
    test "the operator is refused the summary and marking failed" do
      id = SecurityAlerts.platform_notice!()
      notice = dispatch!(id)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.deliver_alert_summary(notice, actor: operator())

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.mark_alert_dispatch_failed(notice, actor: operator())

      assert [%{"failed_at" => nil, "alert_sent_at" => nil}] = SecurityAlerts.dispatches()
    end

    test "the triggers still deliver every channel" do
      for channel <- ~w(site platform notice), do: SecurityAlerts.insert_dispatch!(channel)
      SecurityAlerts.platform_notice!()

      SecurityAlerts.deliver()

      assert Enum.all?(
               SecurityAlerts.dispatches(),
               &match?(%NaiveDateTime{}, &1["alert_sent_at"])
             )
    end
  end
end
