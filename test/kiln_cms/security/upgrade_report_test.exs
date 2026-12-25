defmodule KilnCMS.Security.UpgradeReportTest do
  @moduledoc """
  `KilnCMS.Security.UpgradeReport` (ADR 0121): what a report may hold, which
  reports close the request they name, what happens to an outcome or reason
  this release has no name for, and who may write and read one.

  `async: false`: the reports here close the installation's one open
  request (see `KilnCMS.Security.UpgradeRequestTest`).
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.Upgrades

  alias KilnCMS.Security
  alias KilnCMS.Security.UpgradeReport
  alias KilnCMS.Security.UpgradeRequestSweepWorker
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log

  @upgraded %{
    outcome: "upgraded",
    from_version: "1.18.1",
    to_version: "1.18.2",
    trigger: "button"
  }

  defp report(attrs, updater), do: Security.report_upgrade(attrs, actor: updater)
  defp report!(attrs, updater), do: Security.report_upgrade!(attrs, actor: updater)

  defp upgraded(request, updater),
    do: report!(Map.put(@upgraded, :request_id, request.id), updater)

  defp reports, do: Security.list_upgrade_reports!(actor: user(:admin), page: false)

  describe "a report" do
    test "stores what the updater did, under the actor's credential" do
      updater = updater()

      report =
        report!(
          %{
            outcome: "rolled_back",
            reason: "health_check_failed",
            from_version: "1.18.1",
            to_version: "1.18.2",
            trigger: "automatic"
          },
          updater
        )

      assert report.outcome == :rolled_back
      assert report.reason == :health_check_failed
      assert report.from_version == "1.18.1"
      assert report.to_version == "1.18.2"
      assert report.trigger == :automatic
      assert report.request_id == nil
      assert report.credential_id == updater.credential_id
      assert %DateTime{} = report.reported_at

      assert [stored] = reports()
      assert stored.id == report.id
    end

    test "every known outcome, reason and trigger is stored as itself" do
      updater = updater()

      for outcome <- UpgradeReport.terminal_outcomes(), reason <- UpgradeReport.reasons() do
        report =
          report!(
            Map.merge(@upgraded, %{
              outcome: Atom.to_string(outcome),
              reason: Atom.to_string(reason)
            }),
            updater
          )

        assert {report.outcome, report.reason} == {outcome, reason}
      end

      for trigger <- UpgradeReport.triggers() do
        assert report!(%{@upgraded | trigger: Atom.to_string(trigger)}, updater).trigger ==
                 trigger
      end
    end

    test "the credential is the actor's, never an input" do
      assert {:error, %Ash.Error.Invalid{}} =
               report(Map.put(@upgraded, :credential_id, Ash.UUID.generate()), updater())

      assert reports() == []
    end

    test "has no free text, no log lines and no reference to a user" do
      names = UpgradeReport |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

      assert Enum.sort(names) ==
               Enum.sort([
                 :id,
                 :outcome,
                 :reason,
                 :from_version,
                 :to_version,
                 :trigger,
                 :request_id,
                 :credential_id,
                 :reported_at
               ])

      assert Ash.Resource.Info.relationships(UpgradeReport) == []

      for extra <- [%{message: "boom"}, %{log: "line"}, %{detail: "x"}, %{reported_at: now()}] do
        assert {:error, %Ash.Error.Invalid{}} = report(Map.merge(@upgraded, extra), updater())
      end
    end

    test "is append-only: there is no update or destroy" do
      types = UpgradeReport |> Ash.Resource.Info.actions() |> Enum.map(& &1.type) |> Enum.uniq()
      assert Enum.sort(types) == [:create, :read]
    end

    defp now, do: DateTime.utc_now()
  end

  describe "the versions" do
    test "are final versions, checked as a request's is" do
      for bad <- ["1.18", "v1.18.2", "1.18.2-rc.1", "1.18.2+build", "01.18.2", "latest"] do
        assert {:error, %Ash.Error.Invalid{}} = report(%{@upgraded | to_version: bad}, updater())

        assert {:error, %Ash.Error.Invalid{}} =
                 report(%{@upgraded | from_version: bad}, updater())
      end

      assert reports() == []
    end

    test "both are required for an upgrade, a failure and a rollback" do
      for outcome <- ["upgraded", "failed", "rolled_back"],
          missing <- [:from_version, :to_version] do
        attrs = @upgraded |> Map.put(:outcome, outcome) |> Map.delete(missing)

        assert {:error, %Ash.Error.Invalid{}} = report(attrs, updater()),
               "#{outcome} without #{missing}"
      end
    end

    test "a refusal may name neither: the running image may be no release at all" do
      report = report!(%{outcome: "refused", reason: "not_signed", trigger: "button"}, updater())

      assert report.outcome == :refused
      assert report.from_version == nil
      assert report.to_version == nil
    end
  end

  describe "the trigger" do
    # A report is never refused for version skew: a newer updater's trigger
    # is stored under the fallback, and the report does what it would have.
    test "one this release has no name for is stored as :unknown, and the report still closes" do
      updater = updater()
      request = claimed!(updater)

      assert {:ok, report} =
               report(Map.merge(@upgraded, %{trigger: "cron", request_id: request.id}), updater)

      assert report.trigger == :unknown
      assert report.outcome == :upgraded
      assert stored(request).state == "closed"

      assert [%{metadata: %{"trigger" => "unknown", "closed_request" => true}}] =
               events(:upgrade_report_received)
    end

    test "a missing one, or one that is no name at all, is refused" do
      assert {:error, %Ash.Error.Invalid{}} = report(Map.delete(@upgraded, :trigger), updater())

      for bad <- ["", "Cron", "a b", "drop;table", String.duplicate("a", 65)] do
        assert {:error, %Ash.Error.Invalid{}} = report(%{@upgraded | trigger: bad}, updater()),
               "#{inspect(bad)} was taken"
      end

      assert reports() == []
    end
  end

  describe "the list" do
    test "is newest first, and its second page follows the first" do
      updater = updater()
      for _n <- 1..5, do: report!(@upgraded, updater)
      admin = user(:admin)

      assert {:ok, first} = Security.list_upgrade_reports(actor: admin, page: [limit: 2])
      assert length(first.results) == 2
      assert first.more?

      assert {:ok, second} =
               Security.list_upgrade_reports(
                 actor: admin,
                 page: [limit: 2, after: List.last(first.results).__metadata__.keyset]
               )

      assert length(second.results) == 2

      all = Enum.map(reports(), & &1.id)
      assert Enum.map(first.results ++ second.results, & &1.id) == Enum.take(all, 4)

      for [newer, older] <- Enum.chunk_every(reports(), 2, 1, :discard) do
        refute DateTime.before?(newer.reported_at, older.reported_at)
      end
    end
  end

  describe "the event and the report commit together, or neither does" do
    # `Security.with_actor(nil, ...)` takes the log's writer away, so the
    # event cannot be written.
    test "a report whose event cannot be written is not stored, and closes nothing" do
      updater = updater()
      request = claimed!(updater)
      before = stored(request)

      assert {:error, _error} =
               Security.with_actor(nil, fn ->
                 report(Map.put(@upgraded, :request_id, request.id), updater)
               end)

      assert reports() == []
      assert stored(request) == before
      assert events(:upgrade_request_closed) == []
      assert events(:upgrade_report_received) == []

      # The same report, with the log writable, goes through.
      assert %{request_id: _} = upgraded(request, updater)
      assert stored(request).state == "closed"
    end
  end

  describe "an outcome or reason this release has no name for" do
    test "an unknown outcome is stored as :unknown, and an unknown reason as :other" do
      report =
        report!(
          %{@upgraded | outcome: "paused_for_review"} |> Map.put(:reason, "quota_exceeded_2"),
          updater()
        )

      assert report.outcome == :unknown
      assert report.reason == :other
      assert [%UpgradeReport{outcome: :unknown, reason: :other}] = reports()
    end

    test "no atom is made from what the updater sent" do
      name = "never_an_atom_#{System.unique_integer([:positive])}"
      report!(%{@upgraded | outcome: name} |> Map.put(:reason, name), updater())

      assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    end

    test "an unknown outcome is not terminal: it closes nothing" do
      updater = updater()
      request = claimed!(updater)

      report =
        report!(
          %{outcome: "paused_for_review", trigger: "button", request_id: request.id},
          updater
        )

      assert report.outcome == :unknown
      assert stored(request).state == "claimed"
      refute UpgradeReport.terminal?(:unknown)
      refute UpgradeReport.terminal?(%UnknownAtom{value: "paused"})
    end

    test "text outside the narrow shape is refused" do
      for bad <- [
            "",
            "Upgraded",
            "up graded",
            "up-graded",
            "upgraded!",
            "drop table;",
            String.duplicate("a", 65)
          ] do
        assert {:error, %Ash.Error.Invalid{}} = report(%{@upgraded | outcome: bad}, updater()),
               "accepted the outcome #{inspect(bad)}"

        unless bad == "" do
          assert {:error, %Ash.Error.Invalid{}} =
                   report(Map.put(@upgraded, :reason, bad), updater()),
                 "accepted the reason #{inspect(bad)}"
        end
      end

      assert {:error, %Ash.Error.Invalid{}} = report(Map.delete(@upgraded, :outcome), updater())
      assert reports() == []
    end

    test "a row a newer release of the app wrote loads as unknown, not as an error" do
      report = report!(Map.put(@upgraded, :reason, "superseded"), updater())
      from_newer_release!(report, "upgrade_reports", "outcome", "partially_upgraded")
      from_newer_release!(report, "upgrade_reports", "reason", "never_heard_of_it")
      from_newer_release!(report, "upgrade_reports", "trigger", "scheduled")

      assert [loaded] = reports()
      assert loaded.outcome == %UnknownAtom{value: "partially_upgraded"}
      assert loaded.reason == %UnknownAtom{value: "never_heard_of_it"}
      assert loaded.trigger == %UnknownAtom{value: "scheduled"}
      assert to_string(loaded.outcome) == "partially_upgraded"
    end
  end

  describe "closing the request a report names" do
    test "a terminal report from the credential that claimed it closes a claimed request" do
      for outcome <- UpgradeReport.terminal_outcomes() do
        updater = updater()
        request = claimed!(updater)

        report =
          report!(
            Map.merge(@upgraded, %{outcome: Atom.to_string(outcome), request_id: request.id}),
            updater
          )

        closed = Security.get_upgrade_request!(request.id, actor: user(:admin))
        assert closed.state == :closed, "#{outcome} did not close it"
        assert %DateTime{} = closed.closed_at
        assert report.request_id == request.id
        assert Security.open_upgrade_request!(actor: updater) == nil
      end
    end

    test "another credential's report is stored and closes nothing" do
      request = claimed!(updater())
      other = updater()

      report = upgraded(request, other)

      assert report.credential_id == other.credential_id
      assert stored(request).state == "claimed"
      assert events(:upgrade_request_closed) == []
      assert [%{metadata: %{"closed_request" => false}}] = events(:upgrade_report_received)
    end

    test "any credential's terminal report closes a pending request" do
      updater = updater()
      request = request!()

      report!(
        %{outcome: "refused", reason: "skipped_minor", trigger: "button", request_id: request.id},
        updater
      )

      assert stored(request).state == "closed"

      assert [event] = events(:upgrade_request_closed)
      assert event.target_id == request.id
      assert event.actor_id == nil

      assert event.metadata == %{
               "target_version" => "1.18.2",
               "outcome" => "refused",
               "credential_id" => updater.credential_id,
               "was" => "pending"
             }
    end

    test "a report naming an expired request is stored and closes nothing" do
      updater = updater()
      request = time_out!(claimed!(updater))
      :ok = UpgradeRequestSweepWorker.sweep()

      assert %UpgradeReport{outcome: :upgraded} = upgraded(request, updater)
      assert stored(request).state == "expired"
    end

    test "nor does one naming a request whose time ran out and nothing has swept" do
      updater = updater()
      request = time_out!(claimed!(updater))

      assert %UpgradeReport{} = upgraded(request, updater)
      assert stored(request).state == "claimed"
      assert events(:upgrade_request_closed) == []
    end

    test "a report naming a cancelled request is stored and closes nothing" do
      admin = user(:admin)
      request = Security.cancel_upgrade_request!(request!("1.18.2", admin), actor: admin)

      assert %UpgradeReport{} = upgraded(request, updater())
      assert stored(request).state == "cancelled"
    end

    test "a report naming a closed request is stored, and the request stays as it was closed" do
      updater = updater()
      request = claimed!(updater)
      upgraded(request, updater)
      closed = Security.get_upgrade_request!(request.id, actor: user(:admin))

      assert %UpgradeReport{} =
               report!(
                 %{
                   outcome: "failed",
                   reason: "boot_failed",
                   from_version: "1.18.1",
                   to_version: "1.18.2",
                   trigger: "button",
                   request_id: request.id
                 },
                 updater
               )

      again = Security.get_upgrade_request!(request.id, actor: user(:admin))
      assert again.state == :closed
      assert again.closed_at == closed.closed_at
      assert length(events(:upgrade_request_closed)) == 1
      assert length(reports()) == 2
    end

    test "a report naming a request that does not exist is stored" do
      missing = Ash.UUID.generate()

      assert %UpgradeReport{request_id: ^missing} =
               report!(Map.put(@upgraded, :request_id, missing), updater())

      assert [%{metadata: %{"closed_request" => false, "request_id" => ^missing}}] =
               events(:upgrade_report_received)
    end

    test "a report that names no request leaves the open one alone" do
      updater = updater()
      request = claimed!(updater)

      report!(%{@upgraded | trigger: "automatic"}, updater)

      assert stored(request).state == "claimed"
    end

    test "a report fails, and is not stored, when the request it names cannot be read" do
      updater = updater()
      request = claimed!(updater)

      Security.with_upgrades_actor(nil, fn ->
        assert {:error, %Ash.Error.Forbidden{}} =
                 report(Map.put(@upgraded, :request_id, request.id), updater)
      end)

      assert reports() == []
      assert stored(request).state == "claimed"
    end
  end

  describe "the event" do
    test "a report is recorded, with what it said and whether it closed its request" do
      updater = updater()
      request = claimed!(updater)

      report =
        report!(
          %{
            outcome: "failed",
            reason: "boot_failed",
            from_version: "1.18.1",
            to_version: "1.18.2",
            trigger: "button",
            request_id: request.id
          },
          updater
        )

      assert [event] = events(:upgrade_report_received)
      assert event.target_type == "upgrade_report"
      assert event.target_id == report.id
      assert event.actor_id == nil

      assert event.metadata == %{
               "outcome" => "failed",
               "reason" => "boot_failed",
               "from_version" => "1.18.1",
               "to_version" => "1.18.2",
               "trigger" => "button",
               "request_id" => request.id,
               "credential_id" => updater.credential_id,
               "closed_request" => true
             }
    end

    test "reading reports records nothing" do
      admin = user(:admin)
      report = report!(@upgraded, updater())
      before = event_counts()

      Security.list_upgrade_reports!(actor: admin)
      Security.get_upgrade_report!(report.id, actor: admin)

      assert event_counts() == before
    end
  end

  describe "a platform admin's API key" do
    for access <- [:read, :draft_write, :read_write] do
      test "with #{access} access reads no report" do
        admin = user(:admin)
        key = with_api_key(admin, unquote(access))
        report = report!(@upgraded, updater())

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_upgrade_reports(actor: key, authorize_with: :error, page: false)

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.get_upgrade_report(report.id, actor: key, authorize_with: :error)

        assert Security.list_upgrade_reports!(actor: key, page: false) == []
        refute Security.can_report_upgrade?(key, @upgraded)

        # The same admin, signed in, reads it.
        assert {:ok, [_one]} =
                 Security.list_upgrade_reports(actor: admin, authorize_with: :error, page: false)
      end
    end
  end

  describe "who may do what" do
    test "the updater writes a report, and reads none" do
      updater = updater()
      assert Security.can_report_upgrade?(updater, @upgraded)
      report = report!(@upgraded, updater)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.list_upgrade_reports(actor: updater, authorize_with: :error)

      assert {:error, %Ash.Error.Forbidden{}} =
               Security.get_upgrade_report(report.id, actor: updater, authorize_with: :error)

      assert Security.list_upgrade_reports!(actor: updater, page: false) == []
    end

    test "a platform admin reads reports, and writes none" do
      admin = user(:admin)
      report = report!(@upgraded, updater())

      assert {:ok, [_one]} =
               Security.list_upgrade_reports(actor: admin, authorize_with: :error, page: false)

      assert {:ok, %UpgradeReport{}} =
               Security.get_upgrade_report(report.id, actor: admin, authorize_with: :error)

      refute Security.can_report_upgrade?(admin, @upgraded)
      assert {:error, %Ash.Error.Forbidden{}} = report(@upgraded, admin)
    end

    test "everyone else gets nothing: a site's admin, an editor, a viewer, an API key, no actor" do
      report!(@upgraded, updater())

      for {who, actor} <- [{:system_upgrades, Security.upgrades_system()} | others()] do
        refute Security.can_report_upgrade?(actor, @upgraded), "#{who}"
        assert {:error, %Ash.Error.Forbidden{}} = report(@upgraded, actor), "#{who} reported"

        assert {:error, %Ash.Error.Forbidden{}} =
                 Security.list_upgrade_reports(actor: actor, authorize_with: :error),
               "#{who} listed"

        assert Security.list_upgrade_reports!(actor: actor, page: false) == [], "#{who}"
      end

      assert length(reports()) == 1
    end
  end
end
