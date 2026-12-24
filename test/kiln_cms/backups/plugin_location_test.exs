defmodule KilnCMS.Backups.PluginLocationTest do
  @moduledoc """
  A plugin's backup destination that tells where it writes, through the
  optional `c:Kiln.BackupDestination.location/1` (kiln_plugin 1.8, #3118):
  its location as `Destination.location/1` normalizes it, overlap and
  pinning on save, retention's `prune_blocker/3`, and the key sends are
  recorded under, which must not move.

  `async: false`: the installed adapters are VM-global application env.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.BackupSchedules, only: [platform_admin: 0]
  import KilnCMS.Test.LocatedDestinations, only: [location_calls: 0]

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Destination, Retention}
  alias KilnCMS.Test.BackupDestinations.{Fake, ResumableFake}
  alias KilnCMS.Test.LocatedDestinations
  alias KilnCMS.Test.LocatedDestinations.{Located, LocatedOther}

  # `located_test` as it was before its plugin implemented `location/1`.
  defmodule Legacy do
    @moduledoc false
    use Kiln.BackupDestination

    @impl Kiln.BackupDestination
    def kind, do: "located_test"
    @impl Kiln.BackupDestination
    def label, do: "located_test (legacy)"
    @impl Kiln.BackupDestination
    defdelegate fields, to: KilnCMS.Test.LocatedDestinations.Located
    @impl Kiln.BackupDestination
    def supports, do: [:list, :delete]
    @impl Kiln.BackupDestination
    def validate(_config), do: :ok
    @impl Kiln.BackupDestination
    def test(_config), do: :ok
    @impl Kiln.BackupDestination
    def put(_config, _file, _opts), do: :ok
    @impl Kiln.BackupDestination
    def list(_config), do: {:ok, []}
    @impl Kiln.BackupDestination
    def get(_config, _ref, _to), do: :ok
    @impl Kiln.BackupDestination
    def delete(_config, _ref), do: :ok
    @impl Kiln.BackupDestination
    def describe(_config), do: "legacy"
  end

  @kind "located_test"
  @other "located_other_test"
  @env {:rclone, "r2", ["kiln"]}

  setup do
    LocatedDestinations.install!([Fake, ResumableFake, Located, LocatedOther])
  end

  defp install(adapters),
    do: Application.put_env(:kiln_cms, Destination, extra_adapters: adapters)

  # The deadline shortened, for a plugin that never answers.
  defp short_deadline(ms \\ 500) do
    settings = Application.get_env(:kiln_cms, Destination, [])

    Application.put_env(
      :kiln_cms,
      Destination,
      Keyword.put(settings, :location_timeout_ms, ms)
    )
  end

  # `fun`'s answer, having taken less than `ms`.
  defp within(ms, fun) do
    {micros, result} = :timer.tc(fun)
    assert micros < ms * 1000, "took #{div(micros, 1000)} ms"
    result
  end

  # The stored row under other settings: a plugin that answered when it was
  # saved and blocks now.
  defp store_settings!(destination, settings),
    do: Ash.Seed.update!(destination, %{settings: settings})

  defp config(kind, settings, secrets \\ %{}),
    do: %Config{kind: kind, settings: settings, secrets: secrets}

  defp row(kind, settings), do: %{id: Ecto.UUID.generate(), kind: kind, settings: settings}

  defp subject(%{id: id, kind: kind, settings: settings}),
    do: %Config{id: id, key: "dest:" <> id, kind: kind, settings: settings}

  defp located(store, path, extra \\ %{}),
    do: Map.merge(%{"store" => store, "path" => path}, extra)

  defp create(kind, settings) do
    Backups.create_backup_destination(
      %{name: "Plugin #{System.unique_integer([:positive])}", kind: kind, settings: settings},
      actor: platform_admin()
    )
  end

  defp edit(destination, settings),
    do:
      Backups.update_backup_destination(destination, %{settings: settings},
        actor: platform_admin()
      )

  defp messages(%{errors: errors}), do: Enum.map_join(errors, "\n", & &1.message)

  describe "Destination.location/1" do
    test "a plugin's answer, normalized under its kind" do
      assert Destination.location(config(@kind, located("eu-1", "kiln/prod"))) ==
               {:plugin, @kind, "eu-1", ["kiln", "prod"]}

      assert Destination.location(config(@kind, located("eu-1", ""))) ==
               {:plugin, @kind, "eu-1", []}
    end

    test "is called with the settings only, never the secrets" do
      Destination.location(config(@kind, located("eu-1", "kiln"), %{"token" => "s3cr3t"}))
      assert_received {:location_called, @kind, secrets}
      assert secrets == %{}
    end

    test "is :unknown when the plugin can't tell, breaks, or answers another shape" do
      for mode <-
            ~w(unknown raise throw exit task_exit bad_shape bad_segments bad_namespace improper) do
        assert Destination.location(
                 config(@kind, located("eu-1", "kiln", %{"location_mode" => mode}))
               ) ==
                 :unknown,
               mode
      end
    end

    test "is :timed_out, never :unknown, when the plugin doesn't answer in time (#3864)" do
      short_deadline()
      sleeping = config(@kind, located("eu-1", "kiln", %{"location_mode" => "sleep"}))

      assert within(1500, fn -> Destination.location(sleeping) end) == :timed_out
    end

    test "is :timed_out when what the plugin waits for doesn't answer it (#3864)" do
      # Its own wait, and one in a task linked to it.
      for mode <- ~w(own_timeout linked_timeout) do
        waiting = config(@kind, located("eu-1", "kiln", %{"location_mode" => mode}))
        assert Destination.location(waiting) == :timed_out, mode

        own = row(@kind, waiting.settings)
        assert Retention.prune_blocker(subject(own), [own], nil) == :location_timed_out, mode
      end
    end

    test "a linked helper that dies doesn't answer for the plugin (#3864)" do
      short_deadline()
      stuck = config(@kind, located("eu-1", "kiln", %{"location_mode" => "linked_exit"}))
      assert Destination.location(stuck) == :timed_out
    end

    test "many rows are read at once, each distinct one once, under one deadline (#3864)" do
      short_deadline()

      sleeping =
        for n <- 1..10,
            do: config(@kind, located("eu-1", "p#{n}", %{"location_mode" => "sleep"}))

      told = config(@kind, located("eu-1", "kiln"), %{"token" => "s3cr3t"})
      core = config("rclone", %{"remote_name" => "r2", "path" => "kiln"})

      read =
        within(1500, fn -> Destination.plugin_locations([told, core, told | sleeping]) end)

      assert map_size(read) == 11
      assert Destination.location(told, read) == {:plugin, @kind, "eu-1", ["kiln"]}
      assert Destination.location(hd(sleeping), read) == :timed_out
      assert Destination.location(core, read) == {:rclone, "r2", ["kiln"]}
      assert length(location_calls()) == 11
    end

    test "is :unknown for a plugin without location/1, and for a kind not installed" do
      assert Destination.location(config("fake", %{"mode" => "ok"})) == :unknown
      assert Destination.location(config("gone_test", located("eu-1", "kiln"))) == :unknown

      install([Legacy])
      assert Destination.location(config(@kind, located("eu-1", "kiln"))) == :unknown
    end

    test "Kiln's own kinds are unchanged" do
      assert Destination.location(config("rclone", %{"remote_name" => "r2", "path" => "kiln"})) ==
               {:rclone, "r2", ["kiln"]}
    end
  end

  describe "overlap?/2 and possible_overlap?/2" do
    test "one path inside the other, in the same kind and store" do
      a = {:plugin, @kind, "eu-1", ["kiln"]}

      for {b, expected} <- [
            {{:plugin, @kind, "eu-1", ["kiln", "prod"]}, true},
            {{:plugin, @kind, "eu-1", ["kiln"]}, true},
            {{:plugin, @kind, "eu-1", []}, true},
            {{:plugin, @kind, "eu-1", ["other"]}, false},
            {{:plugin, @kind, "us-1", ["kiln"]}, false},
            {{:plugin, @other, "eu-1", ["kiln"]}, false},
            {{:rclone, "eu-1", ["kiln"]}, false},
            {:unknown, false}
          ] do
        assert Destination.overlap?(a, b) == expected, inspect(b)
        assert Destination.overlap?(b, a) == expected, inspect(b)
        assert Destination.possible_overlap?(a, b) == expected, inspect(b)
      end
    end
  end

  describe "target_key/2" do
    # The fingerprint a plugin's kind had before #3118: of its settings.
    defp settings_key(key, %Config{kind: kind, settings: settings}) do
      fingerprint =
        :sha256
        |> :crypto.hash(:erlang.term_to_binary({:settings, kind, settings}))
        |> Base.encode16(case: :lower)
        |> binary_part(0, 16)

      key <> "|" <> fingerprint
    end

    test "a plugin kind keeps its settings fingerprint whether or not it tells where it writes" do
      entry = %{"key" => "dest:abc", "source" => "db"}
      config = config(@kind, located("eu-1", "kiln"))
      expected = settings_key("dest:abc", config)

      assert Destination.target_key(entry, config) == expected

      install([Legacy])
      assert Destination.target_key(entry, config) == expected

      install([])
      assert Destination.target_key(entry, config) == expected
    end

    test "never calls the plugin" do
      Destination.target_key(%{"key" => "dest:abc"}, config(@kind, located("eu-1", "kiln")))
      refute_received {:location_called, _kind, _secrets}
    end
  end

  describe "saving a plugin's destination" do
    test "a new one inside another of its kind and store is refused" do
      assert {:ok, _} = create(@kind, located("eu-1", "kiln"))

      assert {:error, error} = create(@kind, located("eu-1", "kiln/prod"))
      assert messages(error) =~ "this is, contains or is inside another destination"

      assert {:error, _} = create(@kind, located("eu-1", ""))
    end

    test "beside it, in another store, or of another kind, it is saved" do
      assert {:ok, _} = create(@kind, located("eu-1", "kiln"))
      assert {:ok, _} = create(@kind, located("eu-1", "other"))
      assert {:ok, _} = create(@kind, located("us-1", "kiln"))
      assert {:ok, _} = create(@other, located("eu-1", "kiln"))
    end

    test "one that can't tell where it writes is checked against nothing" do
      assert {:ok, _} = create(@kind, located("eu-1", "kiln"))
      assert {:ok, _} = create(@kind, located("eu-1", "kiln", %{"location_mode" => "raise"}))
      assert {:ok, _} = create("fake", %{"mode" => "ok"})
      assert {:ok, _} = create("fake", %{"mode" => "ok"})
    end

    test "an edit can't move it, but may change what isn't where it writes" do
      {:ok, d} = create(@kind, located("eu-1", "kiln"))

      assert {:error, error} = edit(d, located("eu-1", "elsewhere"))
      assert messages(error) =~ "where a destination writes can't be changed"
      assert {:error, _} = edit(d, located("us-1", "kiln"))

      assert {:ok, d} = edit(d, located("eu-1", "kiln", %{"note" => "nightly"}))
      assert d.settings["note"] == "nightly"
    end

    test "one saved before its plugin had location/1 is held from its first edit" do
      install([Legacy])
      {:ok, d} = create(@kind, located("eu-1", "kiln"))
      assert {:ok, d} = edit(d, located("eu-1", "moved-while-legacy"))

      install([Located])
      assert {:error, error} = edit(d, located("eu-1", "kiln"))
      assert messages(error) =~ "where a destination writes can't be changed"
      assert {:ok, _} = edit(d, located("eu-1", "moved-while-legacy", %{"note" => "x"}))
    end

    test "an edit is let through while the stored settings can't tell where it writes" do
      {:ok, d} = create(@kind, located("eu-1", "kiln", %{"location_mode" => "raise"}))
      assert {:ok, d} = edit(d, located("eu-1", "anywhere", %{"location_mode" => "raise"}))
      assert {:ok, _d} = edit(d, located("eu-1", "else", %{"location_mode" => "unknown"}))
    end

    test "an edit after which it can't tell any more is refused (#3864)" do
      {:ok, d} = create(@kind, located("us-1", "kiln"))

      for mode <- ~w(unknown raise exit bad_shape) do
        assert {:error, error} = edit(d, located("us-1", "moved", %{"location_mode" => mode}))
        assert messages(error) =~ "the plugin can't tell where the destination writes", mode
      end

      # Even in place: nothing shows that it stays there.
      assert {:error, _} = edit(d, located("us-1", "kiln", %{"location_mode" => "unknown"}))

      # A blank required field is what to fix, so it is what the error names.
      assert {:error, error} = edit(d, %{"path" => "kiln", "location_mode" => "unknown"})
      refute messages(error) =~ "the plugin can't tell"
      assert messages(error) =~ "required"
      assert {:ok, _} = edit(d, located("us-1", "kiln", %{"note" => "still editable"}))
    end

    test "a save is refused, in time, when the plugin doesn't answer (#3864)" do
      short_deadline()
      slow = %{"location_mode" => "sleep"}
      refused = "the plugin didn't say in time where its destinations write"

      # A new one, and an edit whose new settings block.
      assert {:error, error} =
               within(5000, fn -> create(@kind, located("eu-1", "kiln", slow)) end)

      assert messages(error) =~ refused

      {:ok, d} = create(@kind, located("eu-1", "kiln"))

      assert {:error, error} =
               within(5000, fn -> edit(d, located("eu-1", "kiln", slow)) end)

      assert messages(error) =~ refused

      # An edit whose stored settings block: it may be a move.
      d = store_settings!(d, located("eu-1", "kiln", slow))
      assert {:error, error} = edit(d, located("eu-1", "elsewhere"))
      assert messages(error) =~ refused
    end

    test "a new one is refused while another of its kind doesn't answer (#3864)" do
      short_deadline()
      {:ok, slow} = create(@kind, located("eu-1", "kiln"))
      store_settings!(slow, located("eu-1", "kiln", %{"location_mode" => "sleep"}))

      assert {:error, error} = create(@kind, located("eu-1", "kiln/inner"))
      assert messages(error) =~ "the plugin didn't say in time"

      # Another plugin's is not compared with it, so it isn't held up either.
      assert {:ok, _} = within(5000, fn -> create(@other, located("eu-1", "kiln")) end)
    end

    test "new credentials don't wait for a plugin that doesn't answer (#3864)" do
      short_deadline()
      {:ok, d} = create(@kind, located("eu-1", "kiln"))
      d = store_settings!(d, located("eu-1", "kiln", %{"location_mode" => "sleep"}))
      location_calls()

      assert {:ok, _} =
               Backups.update_backup_destination(d, %{secrets: %{"token" => "rotated"}},
                 actor: platform_admin()
               )

      assert location_calls() == []
    end

    test "a save asks about each row of the kind once (#3864)" do
      for n <- 1..3, do: {:ok, _} = create(@kind, located("eu-1", "p#{n}"))
      location_calls()

      assert {:ok, d} = create(@kind, located("eu-1", "p4"))
      assert length(location_calls()) == 4

      # Before and after; it stays in place, so no other row is asked about.
      assert {:ok, _} = edit(d, located("eu-1", "p4", %{"note" => "x"}))
      assert length(location_calls()) == 2
    end

    test "an edit that makes it tell where it writes is checked for overlap, as a new one" do
      {:ok, _taken} = create(@kind, located("eu-1", "kiln"))
      {:ok, d} = create(@kind, located("eu-1", "x", %{"location_mode" => "unknown"}))

      assert {:error, error} = edit(d, located("eu-1", "kiln/inner"))
      assert messages(error) =~ "this is, contains or is inside another destination"

      assert {:ok, d} = edit(d, located("eu-1", "own"))
      assert {:ok, _} = edit(d, located("eu-1", "own", %{"note" => "its own place"}))
    end

    test "a plugin without location/1 is edited as before" do
      {:ok, d} = create("fake", %{"mode" => "ok"})
      assert {:ok, _} = edit(d, %{"mode" => "ok", "test_mode" => "fail"})
    end

    test "another plugin's location/1 is never called on a save" do
      {:ok, _} = create(@other, located("eu-1", "kiln"))
      location_calls()

      {:ok, _} = create(@kind, located("eu-1", "kiln"))
      {:ok, _} = create("fake", %{"mode" => "ok"})
      refute_received {:location_called, @other, _secrets}
    end
  end

  describe "prune_blocker/3 for a plugin's destination that tells where it writes" do
    test "prunes while the env remote is unset and nothing of its kind overlaps it" do
      own = row(@kind, located("eu-1", "kiln"))
      beside = row(@kind, located("eu-1", "other"))
      other_store = row(@kind, located("us-1", "kiln"))
      core = row("rclone", %{"remote_name" => "eu-1", "path" => "kiln"})

      assert Retention.prune_blocker(subject(own), [own, beside, other_store, core], nil) == nil
    end

    test "not while BACKUP_RCLONE_REMOTE is set: the remote may reach any store" do
      own = row(@kind, located("eu-1", "kiln"))
      assert Retention.prune_blocker(subject(own), [own], @env) == :env_overlap_unknown
    end

    test "not while another of its kind overlaps it" do
      own = row(@kind, located("eu-1", "kiln"))
      inner = row(@kind, located("eu-1", "kiln/inner"))

      assert Retention.prune_blocker(subject(own), [own, inner], nil) == :destination_overlap
      assert Retention.prune_blocker(subject(inner), [own, inner], nil) == :destination_overlap
    end

    test "not while another plugin's kind, or one of its own that can't tell, is stored" do
      short_deadline()
      own = row(@kind, located("eu-1", "kiln"))

      for neighbour <- [
            row(@other, located("zz", "nowhere")),
            row("fake", %{"mode" => "ok"}),
            row("gone_test", %{}),
            row(@kind, located("eu-1", "other", %{"location_mode" => "raise"})),
            row(@kind, located("eu-1", "other", %{"location_mode" => "unknown"})),
            row(@kind, located("eu-1", "other", %{"location_mode" => "sleep"}))
          ] do
        assert Retention.prune_blocker(subject(own), [own, neighbour], nil) ==
                 :destination_overlap_possible_plugin,
               inspect(neighbour)
      end
    end
  end

  # A plugin that can't tell is pruned as one without location/1; one that
  # ran out of time might have named an overlap.
  describe "a plugin that doesn't answer in time (#3864)" do
    setup do
      short_deadline()
    end

    test "is not pruned, whatever else is stored" do
      own = row(@kind, located("eu-1", "kiln", %{"location_mode" => "sleep"}))
      inner = row(@kind, located("eu-1", "kiln/inner"))

      for rows <- [[own], [own, inner], [own, row("fake", %{"mode" => "ok"})]] do
        assert within(1500, fn -> Retention.prune_blocker(subject(own), rows, nil) end) ==
                 :location_timed_out
      end

      # As every plugin's destination, with or without an answer.
      assert Retention.prune_blocker(subject(own), [own], @env) == :env_overlap_unknown
      assert Retention.describe(:location_timed_out) =~ "didn't say in time where it writes"
    end

    test "a pass over it deletes and lists nothing" do
      {:ok, d} = create(@kind, located("eu-1", "kiln"))
      d = store_settings!(d, located("eu-1", "kiln", %{"location_mode" => "sleep"}))

      assert within(5000, fn ->
               Retention.run_on_destination(System.tmp_dir!(), subject(d), [])
             end) == {:error, :location_timed_out}
    end

    test "prune_states/2 waits for one deadline, not one per row" do
      rows =
        for n <- 1..8 do
          @kind
          |> row(located("eu-1", "p#{n}", %{"location_mode" => "sleep"}))
          |> Map.merge(%{enabled: true, prune: true})
        end

      states = within(1500, fn -> states(rows) end)
      assert Enum.map(states, & &1.reason) == List.duplicate(:location_timed_out, 8)
    end

    test "bin/backup prune reports it, in time" do
      {:ok, d} = create(@kind, located("eu-1", "kiln"))
      store_settings!(d, located("eu-1", "kiln", %{"location_mode" => "sleep"}))

      {_code, output} =
        within(5000, fn ->
          KilnCMS.Backups.CLI.main(["prune", "--json"],
            retention: fn _dir, _opts ->
              {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
            end
          )
        end)

      assert %{"destinations" => [reported]} = Jason.decode!(IO.iodata_to_binary(output))
      assert %{"state" => "blocked", "reason_code" => "location_timed_out"} = reported
      assert reported["reason"] =~ "didn't say in time where it writes"
    end
  end

  describe "prune_states/2 reads each row of a pruned kind once (#3864)" do
    test "and no kind nothing is pruned in" do
      on = %{enabled: true, prune: true}
      own = for n <- 1..5, do: Map.merge(row(@kind, located("eu-1", "p#{n}")), on)
      idle = Map.merge(row(@other, located("eu-1", "x")), %{enabled: true, prune: false})

      states([idle | own])
      calls = location_calls()
      assert length(calls) == 5
      assert Enum.uniq(calls) == [@kind]
    end
  end

  describe "prune_blocker/3: everything else is as before #3118" do
    test "a plugin without location/1 prunes whenever the env remote is unset" do
      own = row("fake", %{"mode" => "ok"})

      rows = [
        own,
        row("fake", %{"mode" => "ok"}),
        row(@kind, located("eu-1", "kiln")),
        row(@kind, located("eu-1", "x", %{"location_mode" => "raise"})),
        row("gone_test", %{})
      ]

      assert Retention.prune_blocker(subject(own), rows, nil) == nil
      assert Retention.prune_blocker(subject(own), rows, @env) == :env_overlap_unknown
    end

    test "a plugin whose location/1 can't tell is a plugin without it" do
      own = row(@kind, located("eu-1", "kiln", %{"location_mode" => "raise"}))
      rows = [own, row(@other, located("eu-1", "kiln")), row("fake", %{"mode" => "ok"})]

      assert Retention.prune_blocker(subject(own), rows, nil) == nil
      assert Retention.prune_blocker(subject(own), rows, @env) == :env_overlap_unknown
    end

    test "Kiln's own destinations are never blocked by a plugin's, nor run its code" do
      own = row("rclone", %{"remote_name" => "eu-1", "path" => "kiln"})

      rows =
        [own, row(@kind, located("eu-1", "kiln"))] ++
          for mode <- ~w(raise throw exit),
              do: row(@kind, located("eu-1", "kiln", %{"location_mode" => mode}))

      assert Retention.prune_blocker(subject(own), rows, nil) == nil
      refute_received {:location_called, _kind, _secrets}
    end

    test "the env remote is not pruned while any plugin's destination is stored" do
      for plugin_row <- [
            row(@kind, located("eu-1", "kiln")),
            row(@kind, located("eu-1", "kiln", %{"location_mode" => "raise"})),
            row("fake", %{"mode" => "ok"})
          ] do
        assert Retention.prune_blocker(:env, [plugin_row], @env) == :destination_unknown
      end

      refute_received {:location_called, _kind, _secrets}
    end
  end

  describe "prune_states/2 and describe/1" do
    test "a blocked plugin destination's reason reaches the state, worded" do
      own = Map.merge(row(@kind, located("eu-1", "kiln")), %{enabled: true, prune: true})
      other = Map.merge(row(@other, located("eu-1", "x")), %{enabled: false, prune: false})

      assert [
               %{id: id, state: :blocked, reason: :destination_overlap_possible_plugin},
               %{state: :off}
             ] =
               Retention.prune_states([own, other],
                 env: nil,
                 env_location: nil,
                 env_prune?: false
               )

      assert id == own.id

      text = Retention.describe(:destination_overlap_possible_plugin)
      assert text =~ "another plugin's backup destination"
      refute text =~ ":destination"
      assert Retention.describe(:destination_unknown) =~ "can't be told"
    end
  end

  defp states(rows),
    do: Retention.prune_states(rows, env: nil, env_location: nil, env_prune?: false)
end
