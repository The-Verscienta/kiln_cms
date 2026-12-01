defmodule KilnCMS.Backups.RetentionPreOperationTest do
  @moduledoc """
  `Retention.plan/4` and `destination_plan/5` with the policy's `held`
  (#2228): a stamp a pre-operation hold keeps is pinned whatever its age, on
  this host and on a destination, takes no keep-count slot, and gets a
  `.hold`. Pure; the policy's read and the last look before a delete are in
  `OperationHoldRetentionTest`.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Backups.{Artifact, Retention}
  alias KilnCMS.Backups.Retention.Policy

  @now 2_000_000_000
  @day 86_400
  @k 14

  @a "20260101-000000"
  @b "20260201-000000"
  @new "20260601-000000"

  defp ago(days), do: @now - round(days * @day)

  defp file(name, role, days),
    do: %{name: name, role: role, part: nil, type: :regular, size: 10, mtime: ago(days)}

  defp db(stamp, days) do
    files = [
      file("kiln-db-#{stamp}.dump", :data, days),
      file(Artifact.sidecar_name(:db, stamp), :sidecar, days)
    ]

    %{stamp: stamp, kind: :db, files: files, partials: []}
  end

  defp media(stamp, days) do
    files = [
      file("kiln-media-#{stamp}.tar.gz", :data, days),
      file(Artifact.sidecar_name(:media, stamp), :sidecar, days)
    ]

    %{stamp: stamp, kind: :media, files: files, partials: []}
  end

  defp inventory(units, extra \\ %{}) do
    Map.merge(
      %{
        units: Map.new(units, &{{&1.stamp, &1.kind}, &1}),
        markers: MapSet.new(),
        work: MapSet.new(),
        strays: []
      },
      extra
    )
  end

  defp ok_run(kinds),
    do: %{
      status: :succeeded,
      origin: :app,
      trigger: "schedule",
      scheduled_components: kinds,
      schedule_ids: ["s"],
      artifacts: Enum.map(kinds, &%{kind: &1, verified: true})
    }

  defp held(stamps), do: Map.new(stamps, &{&1, ["hold-#{&1}"]})

  defp policy(opts \\ []) do
    %Policy{
      keep_days: @k,
      schedules: Keyword.get(opts, :schedules, []),
      held: held(Keyword.get(opts, :held, []))
    }
  end

  defp reasons(entries), do: Map.new(entries, &{{&1.stamp, &1.kind}, &1.reason})

  # Two old sets and a newest one, so the old ones are decided by the age
  # rules unless something holds them.
  defp units, do: [db(@a, 400), media(@a, 400), db(@b, 400), db(@new, 0), media(@new, 0)]
  defp runs, do: Map.new([@a, @b, @new], &{&1, ok_run([:db, :media])})

  describe "a held stamp" do
    test "every unit of it is kept as :pre_operation, however far past BACKUP_KEEP_DAYS" do
      plan = Retention.plan(inventory(units()), runs(), policy(held: [@a]), @now)

      keep = reasons(plan.keep)
      assert keep[{@a, :db}] == :pre_operation
      assert keep[{@a, :media}] == :pre_operation
      assert Map.keys(reasons(plan.delete)) == [{@b, :db}]
    end

    test "is named in the .hold set while it has a data file" do
      plan = Retention.plan(inventory(units()), runs(), policy(held: [@a]), @now)
      assert plan.holds == %{db: [@a], media: [@a]}

      only_sidecar = %{db(@a, 400) | files: [file(Artifact.sidecar_name(:db, @a), :sidecar, 400)]}

      plan =
        Retention.plan(inventory([only_sidecar, db(@new, 0)]), runs(), policy(held: [@a]), @now)

      assert plan.holds == %{db: [], media: []}
    end

    test "takes no keep-count slot: the slot goes to the next newest" do
      rule = %{id: "s", kinds: [:db], keep_count: 1, keep_days: @k}

      plan =
        Retention.plan(
          inventory([db(@a, 400), db(@b, 400), db(@new, 0)]),
          runs(),
          policy(schedules: [rule], held: [@new]),
          @now
        )

      keep = reasons(plan.keep)
      assert keep[{@new, :db}] == :pre_operation
      assert keep[{@b, :db}] == {:keep_count, ["s"]}
      assert Map.keys(reasons(plan.delete)) == [{@a, :db}]
    end

    test "once the hold is gone, the set ages from its own stamp again" do
      plan = Retention.plan(inventory(units()), runs(), policy(held: []), @now)

      deleted = reasons(plan.delete)
      assert Map.has_key?(deleted, {@a, :db})
      assert Map.has_key?(deleted, {@a, :media})
      assert plan.holds == %{db: [], media: []}
    end

    test "a recovery point stays one: the .keep decides first" do
      inventory = inventory(units(), %{markers: MapSet.new([@a])})
      plan = Retention.plan(inventory, runs(), policy(held: [@a]), @now)

      assert reasons(plan.keep)[{@a, :db}] == :recovery_point
      # Still named in a .hold, for a `backup.sh` that only reads those.
      assert @a in plan.holds.db
    end
  end

  describe "on a destination" do
    test "a held stamp's units are never deleted there, sent here or not" do
      key = "dest:x"
      dir_id = "11111111-1111-4111-8111-111111111111"

      sent =
        Map.new([@a, @b, @new], fn stamp ->
          run =
            ok_run([:db])
            |> Map.put(:dir_id, dir_id)
            |> Map.put(:artifacts, [
              %{kind: :db, verified: true, destinations: %{key => %{"status" => "ok"}}, parts: []}
            ])

          {stamp, run}
        end)

      inventory = inventory([db(@a, 400), db(@b, 400), db(@new, 0)], %{key: key})

      plan =
        Retention.destination_plan(inventory, sent, policy(held: [@a]), @now, owners: [dir_id])

      assert Enum.map(plan.delete, & &1.stamp) == [@b]
      assert reasons(plan.keep)[{@a, :db}] == :pre_operation
    end
  end

  describe "Policy (#2228)" do
    test "held/1 groups the holds' ids by stamp, ignoring a hold with none" do
      holds = [
        %{id: "2", stamp: @a},
        %{id: "1", stamp: @a},
        %{id: "3", stamp: @b},
        %{id: "4", stamp: nil}
      ]

      assert Policy.held(holds) == %{@a => ["1", "2"], @b => ["3"]}
    end

    test "validate/1 refuses a malformed held" do
      assert {:ok, _} = Policy.validate(policy(held: [@a]))

      for bad <- [
            nil,
            [],
            %{"not-a-stamp" => ["1"]},
            %{@a => []},
            %{@a => "1"},
            %{@a => [:one]},
            %{123 => ["1"]}
          ] do
        assert {:error, :invalid_policy} = Policy.validate(%{policy() | held: bad}),
               "accepted held: #{inspect(bad)}"
      end
    end

    test "legacy/1 holds nothing" do
      assert Policy.legacy(@k).held == %{}
    end
  end
end
