defmodule KilnCMS.Backups.SchedulerTest do
  @moduledoc """
  The backup scheduler (part of #2219): ticks fire each window once, the
  next window again, nothing before a schedule's baseline, and only the
  latest window after downtime; a deferred window logs once while it is asked
  for every minute; the crontab entry and its switch.

  Ticks are driven with `Scheduler.tick/1` at chosen instants (in the past:
  `request_scheduled/3` refuses a future one). Real `pg_dump` and `tar` run
  where a chain is drained (`:pg_tools`). `async: false`: it changes the
  VM-wide backup config, `PATH`, the crontab key and a `persistent_term`
  rate limit.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureIO
  import ExUnit.CaptureLog
  import KilnCMS.Test.BackupSchedules

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Scheduler, WorkState}
  alias KilnCMS.Test.BackupChain

  @moduletag :capture_log
  @moduletag :pg_tools

  @baseline ~U[2026-03-01 00:00:00.000000Z]

  setup do
    base = Path.join(System.tmp_dir!(), "kiln_bksc_#{System.unique_integer([:positive])}")
    dir = Path.join(base, "backups")
    media = Path.join(base, "media")
    File.mkdir_p!(media)
    File.write!(Path.join(media, "f.bin"), "media")

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: media, keep_days: 3650)
    )

    on_exit(fn ->
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
      File.rm_rf!(base)
    end)

    %{dir: dir}
  end

  defp set_config(overrides) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups), overrides)
    )
  end

  defp due!(attrs \\ %{}), do: force!(schedule!(attrs), baseline_at: @baseline)

  defp reload(s), do: Backups.get_backup_schedule!(s.id, actor: Backups.system())

  defp start_jobs, do: BackupChain.step_jobs(step: "start")

  defp runs, do: Backups.list_runs!(actor: Backups.system())

  defp events(names, fun) do
    ref =
      :telemetry_test.attach_event_handlers(
        self(),
        Enum.map(names, &[:kiln_cms, :backups, :schedule, &1])
      )

    fun.()
    :telemetry.detach(ref)
    collect(ref, [])
  end

  defp collect(ref, acc) do
    receive do
      {[:kiln_cms, :backups, :schedule, name], ^ref, %{count: n}, meta} ->
        collect(ref, [{name, n, meta} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  describe "windows" do
    test "two ticks in the same minute, and one 59 minutes later in the same daily window, fire once" do
      s = due!()

      for at <- [~U[2026-03-10 03:00:05Z], ~U[2026-03-10 03:00:40Z], ~U[2026-03-10 03:59:00Z]] do
        assert :ok = Scheduler.tick(at)
      end

      assert [_one] = start_jobs()
      assert %{last_window_at: ~U[2026-03-10 03:00:00.000000Z]} = reload(s)
    end

    test "the next day fires again" do
      s = due!()
      :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z])
      BackupChain.drain()
      :ok = Scheduler.tick(~U[2026-03-11 03:00:05Z])

      assert length(start_jobs()) == 2
      assert %{last_window_at: ~U[2026-03-11 03:00:00.000000Z]} = reload(s)
    end

    test "a schedule created after today's occurrence first fires tomorrow" do
      s = force!(schedule!(), baseline_at: ~U[2026-03-10 05:00:00.000000Z])

      :ok = Scheduler.tick(~U[2026-03-10 06:00:00Z])
      assert start_jobs() == []
      assert %{last_window_at: nil} = reload(s)

      :ok = Scheduler.tick(~U[2026-03-11 03:00:30Z])
      assert [_] = start_jobs()
      assert %{last_window_at: ~U[2026-03-11 03:00:00.000000Z]} = reload(s)
    end

    test "missed: last_window_at three days back fires the latest window once and emits :missed" do
      s = force!(due!(), last_window_at: ~U[2026-03-07 03:00:00.000000Z])

      {received, log} =
        with_log(fn ->
          events([:missed, :fired], fn ->
            :ok = Scheduler.tick(~U[2026-03-10 09:00:00Z])
            :ok = Scheduler.tick(~U[2026-03-10 09:01:00Z])
          end)
        end)

      assert log =~ "missed earlier windows"
      assert [{:fired, 1, _}, {:missed, 1, %{schedule_ids: [id]}}] = received
      assert id == s.id
      assert [_] = start_jobs()
      assert %{last_window_at: ~U[2026-03-10 03:00:00.000000Z]} = reload(s)
    end

    test "no schedules: no request, no log" do
      assert capture_log(fn -> :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z]) end) == ""
      assert start_jobs() == []
      assert runs() == []
    end
  end

  describe "outcomes" do
    test "deferred: five ticks in one window log one 'waits' line and emit five :deferred events",
         %{dir: dir} do
      set_config(media_dir: nil)
      stamp = "20261101-101010"

      run =
        Backups.start_run!(%{stamp: stamp, trigger: "manual", components: [:db]},
          actor: Backups.system()
        )

      Backups.fail_run!(run, %{error: "pg_dump exited 1"}, actor: Backups.system())
      work = WorkState.path(dir, stamp)
      File.mkdir_p!(work)
      :ok = WorkState.write(work, WorkState.new(stamp))

      {:ok, %{status: :started}} = Backups.request([], Backups.system())
      {:ok, %{status: :queued}} = Backups.request([resume: stamp], Backups.system())
      s = due!()

      {received, log} =
        with_log(fn ->
          events([:deferred, :fired], fn ->
            for minute <- 0..4,
                do: :ok = Scheduler.tick(DateTime.add(~U[2026-03-10 03:00:05Z], minute * 60))
          end)
        end)

      assert length(Regex.scan(~r/waits: a resume of #{stamp} is queued/, log)) == 1
      assert Enum.map(received, &elem(&1, 0)) == List.duplicate(:deferred, 5)
      assert %{last_window_at: nil, last_outcome: :deferred} = reload(s)
    end

    test "refused logs once per window" do
      s = due!()
      set_config(enabled: false)

      {received, log} =
        with_log(fn ->
          events([:refused], fn ->
            :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z])
            :ok = Scheduler.tick(~U[2026-03-10 03:01:05Z])
          end)
        end)

      assert length(Regex.scan(~r/can't run here: :disabled/, log)) == 1
      assert [{:refused, 1, _}] = received

      assert %{last_outcome: :refused, last_window_at: ~U[2026-03-10 03:00:00.000000Z]} =
               reload(s)
    end

    test "no pg_dump on this node: deferred every tick, logged once per window as this node's, never claimed" do
      s = due!()

      {received, log} =
        without_pg_tools(fn ->
          with_log(fn ->
            events([:deferred, :refused], fn ->
              :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z])
              :ok = Scheduler.tick(~U[2026-03-10 03:01:05Z])
            end)
          end)
        end)

      assert length(Regex.scan(~r/waits: :no_pg_dump on this node/, log)) == 1
      refute log =~ "can't run here"
      assert [{:deferred, 1, _}, {:deferred, 1, _}] = received

      assert %{
               last_window_at: nil,
               last_outcome: :deferred,
               last_deferred_window_at: ~U[2026-03-10 03:00:00.000000Z]
             } = reload(s)

      # Back on a node with pg_dump, the same window fires.
      assert [{:fired, 1, _}] =
               events([:fired], fn -> :ok = Scheduler.tick(~U[2026-03-10 03:02:05Z]) end)
    end

    test "no media directory on this node: the narrowing and the media-only refusal say it is this node's configuration" do
      due!(%{components: [:db, :media]})
      due!(%{components: [:media]})
      set_config(media_dir: nil)

      {:ok, log} = with_log(fn -> Scheduler.tick(~U[2026-03-10 03:00:05Z]) end)

      assert log =~ "this node has no media directory configured (MEDIA_DIR): only the database"
      assert log =~ "can't run here: :no_media_dir (this node has no media directory configured"
    end

    test "an unreadable schedule list logs (rate-limited) and does nothing" do
      due!()
      :persistent_term.erase({Scheduler, :unreadable_warned_at})
      on_exit(fn -> :persistent_term.erase({Scheduler, :unreadable_warned_at}) end)

      {received, log} =
        with_log(fn ->
          events([:unreadable], fn ->
            Backups.with_actor(KilnCMS.SystemActor.new(:firing), fn ->
              :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z])
              :ok = Scheduler.tick(~U[2026-03-10 03:01:05Z])
            end)
          end)
        end)

      assert length(Regex.scan(~r/Backup schedules were not checked/, log)) == 1
      assert [{:unreadable, 1, _}, {:unreadable, 1, _}] = received
      assert start_jobs() == []
    end

    test "an invalid schedule is skipped and reported while the others fire" do
      bad = force!(due!(), interval: "every_minute")
      good = due!()

      received =
        events([:invalid, :fired], fn -> :ok = Scheduler.tick(~U[2026-03-10 03:00:05Z]) end)

      assert [{:invalid, 1, %{schedule_ids: [bad_id]}}, {:fired, 1, %{schedule_ids: [good_id]}}] =
               received

      assert bad_id == bad.id
      assert good_id == good.id
    end
  end

  # #2219's done-when: a DB daily and a media weekly schedule fire correctly
  # across a deploy (duplicate ticks) and downtime.
  test "DB daily and media weekly over eight days, with downtime and duplicate ticks" do
    # 2026-03-02 is a Monday.
    db = force!(schedule!(%{components: [:db]}), baseline_at: @baseline)

    media =
      force!(
        schedule!(%{
          components: [:media],
          interval: :weekly,
          time_of_day: ~T[04:00:00],
          starts_on: ~D[2026-03-02]
        }),
        baseline_at: @baseline
      )

    days = Date.range(~D[2026-03-02], ~D[2026-03-09])
    # Nothing ran the scheduler on the 4th and the 5th.
    down = [~D[2026-03-04], ~D[2026-03-05]]

    for day <- days,
        day not in down,
        time <- [~T[03:00:30], ~T[03:01:00], ~T[04:00:30], ~T[04:00:45]] do
      :ok = Scheduler.tick(DateTime.new!(day, time, "Etc/UTC"))
      BackupChain.drain()
    end

    by_schedule = Enum.group_by(runs(), & &1.schedule_ids)

    assert length(by_schedule[[db.id]]) == 6
    assert Enum.all?(by_schedule[[db.id]], &(&1.scheduled_components == [:db]))
    assert Enum.all?(by_schedule[[db.id]], &(&1.trigger == "schedule"))

    assert length(by_schedule[[media.id]]) == 2
    assert Enum.all?(by_schedule[[media.id]], &(&1.scheduled_components == [:media]))
    assert map_size(by_schedule) == 2

    assert %{last_window_at: ~U[2026-03-09 03:00:00.000000Z]} = reload(db)
    assert %{last_window_at: ~U[2026-03-09 04:00:00.000000Z]} = reload(media)
  end

  describe "the crontab" do
    defp crontab do
      plugins = Keyword.fetch!(KilnCMS.Application.oban_config(), :plugins)
      {Oban.Plugins.Cron, opts} = List.keyfind(plugins, Oban.Plugins.Cron, 0)
      opts[:crontab]
    end

    defp put_cron(value) do
      original = Application.fetch_env(:kiln_cms, :backup_scheduler_cron)
      Application.put_env(:kiln_cms, :backup_scheduler_cron, value)

      on_exit(fn ->
        case original do
          {:ok, old} -> Application.put_env(:kiln_cms, :backup_scheduler_cron, old)
          :error -> Application.delete_env(:kiln_cms, :backup_scheduler_cron)
        end
      end)
    end

    test "every minute by default, on its own entry" do
      assert {"* * * * *", Scheduler} = List.keyfind(crontab(), Scheduler, 1)
      assert Scheduler.enabled?()
    end

    test "KILN_BACKUP_SCHEDULER_CRON=false takes it off the crontab, and enabled? says so" do
      for off <- ["false", "off", "", "not a cron"] do
        put_cron(off)
        # An unparseable value warns on stderr at boot; `enabled?/0` is silent.
        capture_io(:stderr, fn -> refute List.keymember?(crontab(), Scheduler, 1) end)
        assert capture_io(:stderr, fn -> refute Scheduler.enabled?() end) == ""
      end
    end

    test "an override replaces the default" do
      put_cron("*/5 * * * *")
      assert {"*/5 * * * *", Scheduler} = List.keyfind(crontab(), Scheduler, 1)
    end

    # The newest slot at least `slack_s` before now (#2875). 2026-03-01 is a
    # Sunday, so 2026-03-06 is a Friday, 03-07 a Saturday, 03-09 a Monday.
    test "expected_tick_at: the cron's newest slot the slack ago" do
      now = ~U[2026-03-01 10:03:30Z]
      assert Scheduler.expected_tick_at(now, 60) == ~U[2026-03-01 10:02:00Z]
      # The slot itself counts.
      assert Scheduler.expected_tick_at(~U[2026-03-01 10:03:00Z], 0) == ~U[2026-03-01 10:03:00Z]

      put_cron("*/10 * * * *")
      assert Scheduler.expected_tick_at(now, 60) == ~U[2026-03-01 10:00:00Z]
      # 10:00 is less than the slack ago: the slot before it.
      assert Scheduler.expected_tick_at(~U[2026-03-01 10:00:30Z], 60) == ~U[2026-03-01 09:50:00Z]

      put_cron("0 * * * *")
      assert Scheduler.expected_tick_at(now, 60) == ~U[2026-03-01 10:00:00Z]

      # Uneven gaps: the evening slot the day before, until 09:00.
      put_cron("0 9,17 * * *")
      assert Scheduler.expected_tick_at(now, 60) == ~U[2026-03-01 09:00:00Z]
      assert Scheduler.expected_tick_at(~U[2026-03-01 08:00:00Z], 60) == ~U[2026-02-28 17:00:00Z]

      put_cron("0 0 1 * *")
      assert Scheduler.expected_tick_at(~U[2026-03-15 12:00:00Z], 60) == ~U[2026-03-01 00:00:00Z]
    end

    # The regression: looking at the next few gaps never saw the weekend, so a
    # healthy weekday-only scheduler read as stale from Saturday on.
    test "expected_tick_at: a weekday-only cron expects nothing over the weekend" do
      put_cron("* * * * 1-5")

      assert Scheduler.expected_tick_at(~U[2026-03-07 12:00:00Z], 60) ==
               ~U[2026-03-06 23:59:00Z]

      assert Scheduler.expected_tick_at(~U[2026-03-09 00:00:30Z], 60) ==
               ~U[2026-03-06 23:59:00Z]

      assert Scheduler.expected_tick_at(~U[2026-03-09 00:10:00Z], 60) ==
               ~U[2026-03-09 00:09:00Z]
    end

    test "expected_tick_at: nil when the scheduler is off or runs only at boot" do
      now = ~U[2026-03-01 10:03:30Z]

      for off <- ["false", "@reboot"] do
        put_cron(off)
        assert Scheduler.expected_tick_at(now, 60) == nil
      end
    end

    test "cron_state/1: on, off, invalid" do
      assert Scheduler.cron_state("* * * * *") == :on
      assert Scheduler.cron_state(" */5 * * * * ") == :on
      assert Scheduler.cron_state("@reboot") == :on

      for off <- [false, nil, "", "false", "off", "FALSE", " Off ", "No"] do
        assert Scheduler.cron_state(off) == :off
      end

      assert Scheduler.cron_state("not a cron") == :invalid
      assert Scheduler.cron_state("61 * * * *") == :invalid
    end

    # #2935: 31 February parses on some Oban releases and then never matches,
    # and `last_at/2` searched for it forever, so the Schedule tab never
    # mounted. Oban 2.24 refuses it at parse; either way the scheduler is not
    # on and no slot is expected. The timeout turns a hang into a failure.
    @tag timeout: 10_000
    test "a cron that can never match is not on, and expects no tick" do
      put_cron("0 0 31 2 *")

      assert Scheduler.cron_state() in [:invalid, :never_matches]
      refute Scheduler.enabled?()
      assert Scheduler.expected_tick_at(~U[2026-03-01 10:03:30Z], 60) == nil
    end

    # The path the Schedule tab takes, with an expression that never matches,
    # built by hand since Oban 2.24 won't parse one. Without the
    # `matches_some_date?/1` guard `last_at/2` searches back forever; the
    # timeout turns that into a failure.
    @tag timeout: 10_000
    test "expected_tick_at_for/3: nil at once for an expression that never matches" do
      feb31 = %{
        Oban.Cron.Expression.parse!("0 0 1 1 *")
        | days: MapSet.new([31]),
          months: MapSet.new([2])
      }

      assert Scheduler.expected_tick_at_for(feb31, ~U[2026-03-01 10:03:30Z], 60) == nil
      assert Scheduler.cron_state(feb31) == :never_matches

      # A parsed expression that matches is read like the configured one.
      assert Scheduler.expected_tick_at_for(
               Oban.Cron.Expression.parse!("0 0 1 * *"),
               ~U[2026-03-15 12:00:00Z],
               60
             ) == ~U[2026-03-01 00:00:00Z]
    end

    # The bound itself, on expressions built by hand: Oban 2.24 won't parse one
    # that never matches, an older or later release may.
    test "matches_some_date?/1: a day that exists in a month named" do
      expression = Oban.Cron.Expression.parse!("0 0 1 1 *")

      at = fn days, months ->
        %{expression | days: MapSet.new(days), months: MapSet.new(months)}
      end

      refute Scheduler.matches_some_date?(at.([31], [2]))
      refute Scheduler.matches_some_date?(at.([30, 31], [2]))
      refute Scheduler.matches_some_date?(at.([31], [4, 6, 9, 11]))
      refute Scheduler.matches_some_date?(%{expression | hours: MapSet.new()})

      assert Scheduler.matches_some_date?(at.([29], [2]))
      assert Scheduler.matches_some_date?(at.([31], [2, 3]))
      assert Scheduler.matches_some_date?(at.([30, 31], [2, 4]))
      assert Scheduler.matches_some_date?(Oban.Cron.Expression.parse!("0 0 29 2 1"))
    end

    # #2983: what the Schedule tab compares with a schedule's interval.
    test "max_tick_gap_minutes/1: the longest wait between ticks, from minutes and hours" do
      assert Scheduler.max_tick_gap_minutes("* * * * *") == 1
      assert Scheduler.max_tick_gap_minutes("*/5 * * * *") == 5
      assert Scheduler.max_tick_gap_minutes("0 */6 * * *") == 360
      assert Scheduler.max_tick_gap_minutes("0 0 * * *") == 24 * 60
      # The wrap from the day's last tick to the next day's first counts.
      assert Scheduler.max_tick_gap_minutes("30 1,2 * * *") == 23 * 60
      assert Scheduler.max_tick_gap_minutes("0 9-17 * * *") == 16 * 60
      # A weekday-only cron spelled out in full restricts nothing.
      assert Scheduler.max_tick_gap_minutes("* * * * 0-6") == 1
    end

    test "max_tick_gap_minutes/1: a weekday restriction waits for the next weekday it names" do
      # Friday 23:59 to Monday 00:00.
      assert Scheduler.max_tick_gap_minutes("* * * * 1-5") == 2 * 24 * 60 + 1
      assert Scheduler.max_tick_gap_minutes("*/5 * * * 1-5") == 2 * 24 * 60 + 5
      # Sunday 03:00 to the next Sunday 03:00.
      assert Scheduler.max_tick_gap_minutes("0 3 * * 0") == 7 * 24 * 60
      # Monday 18:00 to the next Monday 00:00.
      assert Scheduler.max_tick_gap_minutes("0 */6 * * 1") == 7 * 24 * 60 - 18 * 60
      # Every other day: two days apart, the wrap from Saturday to Monday too.
      assert Scheduler.max_tick_gap_minutes("0 0 * * 1,3,5") == 3 * 24 * 60
    end

    test "max_tick_gap_minutes/1: a day-of-month or month restriction counts as a day at least" do
      for cron <- ["* * 1 * *", "* * * 1-6 *", "*/5 * 1-15 * *"] do
        assert Scheduler.max_tick_gap_minutes(cron) == 24 * 60, cron
      end

      # Longer from a weekday restriction as well: kept.
      assert Scheduler.max_tick_gap_minutes("0 3 1 * 0") == 7 * 24 * 60
    end

    test "max_tick_gap_minutes/1: nil when it doesn't tick on a schedule" do
      for value <- [false, "", "false", "not a cron", "@reboot"] do
        assert Scheduler.max_tick_gap_minutes(value) == nil, inspect(value)
      end

      feb31 = %{
        Oban.Cron.Expression.parse!("0 0 1 1 *")
        | days: MapSet.new([31]),
          months: MapSet.new([2])
      }

      assert Scheduler.max_tick_gap_minutes(feb31) == nil
    end

    test "one attempt on the scheduling queue" do
      opts = Scheduler.__opts__()
      assert opts[:queue] == :scheduling
      assert opts[:max_attempts] == 1
    end
  end

  describe "Scheduler.last_tick_at/0" do
    # The prefix Oban is configured with is where `oban_jobs` is read: one
    # that doesn't exist is a database error, which is `:error`, not a raise.
    test "a table it can't read is :error" do
      original = Application.get_env(:kiln_cms, Oban)
      on_exit(fn -> Application.put_env(:kiln_cms, Oban, original) end)

      assert {:ok, nil} = Scheduler.last_tick_at()

      Application.put_env(:kiln_cms, Oban, Keyword.put(original, :prefix, "kiln_no_such_schema"))
      assert Scheduler.last_tick_at() == :error
    end
  end
end
