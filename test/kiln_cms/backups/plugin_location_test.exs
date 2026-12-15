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

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Destination, Retention}
  alias KilnCMS.Test.BackupDestinations.{Fake, ResumableFake}

  # Two plugin kinds that tell where they write: `"store"` names the store,
  # `"path"` the folder in it. `"location_mode"` breaks `location/1` the
  # ways a plugin might. Every call reports the secrets it was handed.
  for {name, kind} <- [{Located, "located_test"}, {LocatedOther, "located_other_test"}] do
    defmodule Module.concat(__MODULE__, name) do
      @moduledoc false
      use Kiln.BackupDestination

      @impl Kiln.BackupDestination
      def kind, do: unquote(kind)
      @impl Kiln.BackupDestination
      def label, do: unquote(kind)

      @impl Kiln.BackupDestination
      def fields do
        [
          %{name: "store", type: :string, required?: true, help: nil},
          %{name: "path", type: :string, required?: false, help: nil},
          %{name: "note", type: :string, required?: false, help: nil},
          %{name: "location_mode", type: :string, required?: false, help: nil},
          %{name: "token", type: :secret, required?: false, help: nil}
        ]
      end

      @impl Kiln.BackupDestination
      def supports, do: [:list, :delete]

      @impl Kiln.BackupDestination
      def location(%Config{settings: settings, secrets: secrets}) do
        send(self(), {:location_called, unquote(kind), secrets})
        answer(settings["location_mode"], settings)
      end

      defp answer("unknown", _settings), do: :unknown
      defp answer("raise", _settings), do: raise("location broke")
      defp answer("throw", _settings), do: throw(:location_broke)
      defp answer("exit", _settings), do: exit(:location_broke)
      defp answer("bad_shape", _settings), do: {:ok, "store/path"}
      defp answer("bad_segments", settings), do: {:ok, {settings["store"], [1, 2]}}
      defp answer("bad_namespace", _settings), do: {:ok, {:store, ["kiln"]}}
      defp answer("improper", settings), do: {:ok, {settings["store"], ["kiln" | "prod"]}}

      defp answer(_mode, settings),
        do: {:ok, {settings["store"], String.split(settings["path"] || "", "/", trim: true)}}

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
      def describe(config), do: "#{config.settings["store"]}/#{config.settings["path"]}"
    end
  end

  # `located_test` as it was before its plugin implemented `location/1`.
  defmodule Legacy do
    @moduledoc false
    use Kiln.BackupDestination

    @impl Kiln.BackupDestination
    def kind, do: "located_test"
    @impl Kiln.BackupDestination
    def label, do: "located_test (legacy)"
    @impl Kiln.BackupDestination
    defdelegate fields, to: KilnCMS.Backups.PluginLocationTest.Located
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

  alias __MODULE__.{Located, LocatedOther}

  @kind "located_test"
  @other "located_other_test"
  @env {:rclone, "r2", ["kiln"]}

  setup do
    original = Application.get_env(:kiln_cms, Destination, [])
    install([Fake, ResumableFake, Located, LocatedOther])
    on_exit(fn -> Application.put_env(:kiln_cms, Destination, original) end)
    :ok
  end

  defp install(adapters),
    do: Application.put_env(:kiln_cms, Destination, extra_adapters: adapters)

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
      for mode <- ~w(unknown raise throw exit bad_shape bad_segments bad_namespace improper) do
        assert Destination.location(
                 config(@kind, located("eu-1", "kiln", %{"location_mode" => mode}))
               ) ==
                 :unknown,
               mode
      end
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

    test "an edit is let through when either side can't tell where it writes" do
      {:ok, d} = create(@kind, located("eu-1", "kiln", %{"location_mode" => "raise"}))
      assert {:ok, d} = edit(d, located("eu-1", "anywhere", %{"location_mode" => "raise"}))
      assert {:ok, _d} = edit(d, located("eu-1", "else", %{"location_mode" => "unknown"}))

      {:ok, e} = create(@kind, located("us-1", "kiln"))
      assert {:ok, _} = edit(e, located("us-1", "moved", %{"location_mode" => "exit"}))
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
      flush_location_calls()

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
      own = row(@kind, located("eu-1", "kiln"))

      for neighbour <- [
            row(@other, located("zz", "nowhere")),
            row("fake", %{"mode" => "ok"}),
            row("gone_test", %{}),
            row(@kind, located("eu-1", "other", %{"location_mode" => "raise"})),
            row(@kind, located("eu-1", "other", %{"location_mode" => "unknown"}))
          ] do
        assert Retention.prune_blocker(subject(own), [own, neighbour], nil) ==
                 :destination_overlap_possible_plugin,
               inspect(neighbour)
      end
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

  defp flush_location_calls do
    receive do
      {:location_called, _kind, _secrets} -> flush_location_calls()
    after
      0 -> :ok
    end
  end
end
