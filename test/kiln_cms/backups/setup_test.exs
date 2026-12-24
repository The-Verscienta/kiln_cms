defmodule KilnCMS.Backups.SetupTest do
  @moduledoc """
  Where backup setup stands (`KilnCMS.Backups.Setup`, part of #2231), from
  `Backups.status/0`-shaped maps: each step's rule, the current step, when
  "protected" is said, and the Backups tab's banner.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.Setup

  @now ~U[2026-12-11 12:00:00Z]

  defp good(days_ago), do: %{at: DateTime.add(@now, -days_ago * 86_400, :second)}

  defp component(attrs \\ %{}),
    do: Map.merge(%{last_good: nil, next_at: nil, stale?: true, failed?: false}, attrs)

  defp status(attrs \\ %{}) do
    Map.merge(
      %{
        configured?: true,
        available?: true,
        reason: nil,
        expected: [:db],
        components: %{db: component()},
        stale?: true,
        failed?: false,
        scheduler_enabled?: true,
        schedules: :none,
        next_at: nil,
        offsite: %{state: :none},
        destinations_stale: [],
        retention: []
      },
      attrs
    )
  end

  defp schedule_entry(enabled?), do: %{schedule: %{enabled: enabled?}, next_at: nil}

  defp row(attrs),
    do:
      Map.merge(
        %{
          id: Ecto.UUID.generate(),
          name: "Remote",
          kind: "fake",
          enabled: true,
          host_key: nil,
          last_test_ok: nil
        },
        attrs
      )

  defp input(attrs) do
    Map.merge(
      %{
        status: status(),
        cron: %{db: {:ok, false}},
        destinations: [],
        env_remote?: false,
        offsite_later?: false,
        offsite_alarm?: false
      },
      attrs
    )
  end

  defp step(input, key), do: input |> Setup.steps() |> Enum.find(&(&1.key == key))

  defp states(input), do: input |> Setup.steps() |> Enum.map(&{&1.key, &1.state})

  describe "a server never backed up" do
    test "the schedule is the current step and the rest are to do" do
      assert states(input(%{})) ==
               [
                 schedule: :current,
                 destination: :todo,
                 test: :todo,
                 encryption: :recommended,
                 backup: :todo
               ]

      assert step(input(%{}), :schedule).reason == :none
      assert Setup.current(Setup.steps(input(%{}))) == :schedule
      assert Setup.protected(Setup.steps(input(%{})), input(%{})) == :no
    end
  end

  describe "the schedule step" do
    test "is done when every expected component has a next window" do
      s =
        status(%{
          expected: [:db, :media],
          components: %{db: component(%{next_at: @now}), media: component(%{next_at: @now})}
        })

      assert step(input(%{status: s, cron: %{}}), :schedule) ==
               %{key: :schedule, state: :done, reason: :scheduled}
    end

    test "is not done while one component has no window, naming it" do
      s =
        status(%{
          expected: [:db, :media],
          components: %{db: component(%{next_at: @now}), media: component()}
        })

      assert %{state: :current, reason: {:partial, [:media]}} =
               step(
                 input(%{status: s, cron: %{db: {:ok, false}, media: {:ok, false}}}),
                 :schedule
               )
    end

    test "is not done while the scheduler is off, even with an enabled schedule" do
      s = status(%{scheduler_enabled?: false, schedules: [schedule_entry(true)]})

      assert %{state: :current, reason: :scheduler_off} = step(input(%{status: s}), :schedule)
    end

    test "says backups can't run here when an enabled schedule can't fire for that" do
      s =
        status(%{available?: false, reason: :no_pg_dump, schedules: [schedule_entry(true)]})

      assert %{state: :current, reason: :unavailable} = step(input(%{status: s}), :schedule)
    end

    test "a paused schedule is not a schedule" do
      s = status(%{schedules: [schedule_entry(false)]})
      assert %{state: :current, reason: :none} = step(input(%{status: s}), :schedule)
    end

    test "unreadable schedules say so" do
      s = status(%{schedules: :unreadable})

      assert %{state: :current, reason: :schedules_unreadable} =
               step(input(%{status: s}), :schedule)
    end

    test "host cron that backed every component up lately is done" do
      assert %{state: :done, reason: :cron} =
               step(input(%{cron: %{db: {:ok, true}}}), :schedule)
    end

    test "a cron read that failed is never done, and says why" do
      assert %{state: :current, reason: :cron_unknown} =
               step(input(%{cron: %{db: {:error, :boom}}}), :schedule)
    end

    test "cron for one component and a schedule for the other is done" do
      s =
        status(%{
          expected: [:db, :media],
          components: %{db: component(), media: component(%{next_at: @now})}
        })

      assert %{state: :done, reason: :scheduled} =
               step(input(%{status: s, cron: %{db: {:ok, true}, media: {:ok, false}}}), :schedule)
    end
  end

  describe "the destination and test steps" do
    test "the env remote is done without a test" do
      i = input(%{env_remote?: true})

      assert %{state: :done, reason: :env} = step(i, :destination)
      assert %{state: :done, reason: :env} = step(i, :test)
    end

    test "an enabled stored destination is done; its test is what decides the test step" do
      untested = input(%{destinations: [row(%{})]})
      assert %{state: :done, reason: :stored} = step(untested, :destination)
      assert %{reason: :untested} = step(untested, :test)

      failed = input(%{destinations: [row(%{last_test_ok: false})]})
      assert %{reason: :failed} = step(failed, :test)
      refute step(failed, :test).state == :done

      passed = input(%{destinations: [row(%{last_test_ok: false}), row(%{last_test_ok: true})]})
      assert %{state: :done, reason: :passed} = step(passed, :test)
    end

    test "a disabled destination's passed test doesn't count" do
      i = input(%{destinations: [row(%{enabled: false, last_test_ok: true})]})

      assert %{reason: :disabled} = step(i, :destination)
      assert %{reason: :no_destination} = step(i, :test)

      # Beside an enabled one that wasn't tested, it still doesn't.
      i =
        input(%{
          destinations: [row(%{enabled: false, last_test_ok: true}), row(%{last_test_ok: nil})]
        })

      assert %{reason: :untested} = step(i, :test)
    end

    test "an SFTP destination waiting for its host key is trust-pending, not done" do
      i = input(%{destinations: [row(%{kind: "sftp", enabled: false, host_key: nil})]})
      assert %{reason: :trust_pending} = step(i, :destination)
      refute step(i, :destination).state == :done

      trusted = input(%{destinations: [row(%{kind: "sftp", enabled: false, host_key: %{}})]})
      assert %{reason: :disabled} = step(trusted, :destination)
    end

    test "unreadable destinations are not done" do
      assert %{state: :todo, reason: :unreadable} =
               step(input(%{destinations: :unreadable}), :destination)
    end

    test "Not now skips both, unless there is a destination already" do
      later = input(%{offsite_later?: true})
      assert %{state: :skipped, reason: :later} = step(later, :destination)
      assert %{state: :skipped, reason: :later} = step(later, :test)

      assert %{state: :done} =
               step(input(%{offsite_later?: true, destinations: [row(%{})]}), :destination)

      assert %{state: :done} = step(input(%{offsite_later?: true, env_remote?: true}), :test)
    end
  end

  describe "the backup step" do
    test "is done when every expected component has a good backup" do
      s =
        status(%{
          expected: [:db, :media],
          components: %{db: component(%{last_good: good(1)}), media: component()}
        })

      refute step(input(%{status: s}), :backup).state == :done

      s = put_in(s.components.media.last_good, good(2))
      assert %{state: :done, reason: :verified} = step(input(%{status: s}), :backup)
    end

    test "says a failure, or why backups can't run here" do
      assert %{reason: :failed} = step(input(%{status: status(%{failed?: true})}), :backup)

      s = status(%{available?: false, reason: :disabled})
      assert %{reason: {:unavailable, :disabled}} = step(input(%{status: s}), :backup)
    end
  end

  describe "protected" do
    defp healthy(attrs \\ %{}) do
      s =
        status(%{
          components: %{db: component(%{next_at: @now, last_good: good(0), stale?: false})},
          stale?: false
        })

      input(Map.merge(%{status: s, env_remote?: true}, attrs))
    end

    test "every step done and the alarm quiet is :yes" do
      i = healthy(%{encryption: %{mode: :recipient, key_ids: ["sha256:ab"], ml_kem?: true}})
      assert Enum.all?(Setup.steps(i), &(&1.state == :done))
      assert Setup.current(Setup.steps(i)) == nil
      assert Setup.protected(Setup.steps(i), i) == :yes
    end

    test "off-site skipped is :local_only" do
      i = healthy(%{env_remote?: false, offsite_later?: true})
      assert Setup.protected(Setup.steps(i), i) == :local_only
    end

    test "never while the alarm says otherwise" do
      for i <- [
            put_in(healthy().status.stale?, true),
            put_in(healthy().status.failed?, true),
            healthy(%{offsite_alarm?: true}),
            put_in(healthy().status.destinations_stale, [%{key: "env"}]),
            put_in(healthy().status.retention, [%{scope: :local, outcome: :skipped}])
          ] do
        assert Setup.protected(Setup.steps(i), i) == :no
      end
    end

    test "alarm?/2 is quiet only when nothing alarms" do
      quiet = healthy().status
      refute Setup.alarm?(quiet, false)
      assert Setup.alarm?(quiet, true)
      assert Setup.alarm?(%{quiet | retention: [%{scope: :cron, outcome: :stopped}]}, false)
      assert Setup.alarm?(%{quiet | destinations_stale: [%{key: "env"}]}, false)
      assert Setup.alarm?(%{quiet | stale?: true}, false)
      assert Setup.alarm?(%{quiet | failed?: true}, false)
    end

    test "never while a step is open" do
      i = healthy(%{env_remote?: false})
      assert Setup.protected(Setup.steps(i), i) == :no
    end
  end

  describe "the encryption step" do
    defp encryption(mode, ml_kem? \\ true), do: %{mode: mode, key_ids: [], ml_kem?: ml_kem?}

    test "is done in key or recipient mode, the mode its reason" do
      for mode <- [:key, :recipient] do
        assert %{state: :done, reason: ^mode} =
                 step(input(%{encryption: encryption(mode)}), :encryption)
      end
    end

    test "off is recommended, never current, before the first backup" do
      i = input(%{encryption: encryption(:off)})
      assert %{state: :recommended, reason: :off} = step(i, :encryption)
      assert Setup.keys() == [:schedule, :destination, :test, :encryption, :backup]

      # Everything before it done: the first backup is current, not encryption.
      healthy_but_backup =
        input(%{
          status: status(%{components: %{db: component(%{next_at: @now})}}),
          env_remote?: true,
          encryption: encryption(:off)
        })

      assert Setup.current(Setup.steps(healthy_but_backup)) == :backup
    end

    test "off on a node without ML-KEM says so" do
      assert %{state: :recommended, reason: :no_ml_kem} =
               step(input(%{encryption: encryption(:off, false)}), :encryption)
    end

    test "absent (a hand-built input) is off, and never raises" do
      assert %{state: :recommended, reason: :off} = step(input(%{}), :encryption)
    end

    test "the four other steps done with encryption off is protected, with no current step" do
      i = healthy(%{encryption: encryption(:off)})
      steps = Setup.steps(i)

      assert Enum.all?(steps, &(&1.state == :done or &1.key == :encryption))
      assert Setup.current(steps) == nil
      assert Setup.protected(steps, i) == :yes
      assert Setup.protected(Setup.steps(healthy()), healthy()) == :yes
    end

    test "off-site skipped with encryption off is still :local_only" do
      i = healthy(%{env_remote?: false, offsite_later?: true, encryption: encryption(:off)})
      assert Setup.protected(Setup.steps(i), i) == :local_only
    end
  end

  describe "the banner" do
    test "shows with no enabled schedule and no backup from the last 8 days" do
      assert Setup.banner?(status(), @now)
      assert Setup.banner?(status(%{schedules: [schedule_entry(false)]}), @now)

      old = status(%{components: %{db: component(%{last_good: good(9)})}})
      assert Setup.banner?(old, @now)
    end

    test "hides once a schedule is on or a backup (cron's included) is recent" do
      refute Setup.banner?(status(%{schedules: [schedule_entry(true)]}), @now)
      refute Setup.banner?(status(%{components: %{db: component(%{last_good: good(8)})}}), @now)
      refute Setup.banner?(status(%{components: %{db: component(%{last_good: good(1)})}}), @now)
    end

    test "never when backups are off here or the schedules can't be read" do
      refute Setup.banner?(status(%{configured?: false}), @now)
      refute Setup.banner?(status(%{schedules: :unreadable}), @now)
    end
  end
end
