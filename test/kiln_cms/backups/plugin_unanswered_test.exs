defmodule KilnCMS.Backups.PluginUnansweredTest do
  @moduledoc """
  A backup destination plugin that blocks or breaks in `backup_destinations/0`,
  `kind/0`, `label/0`, `fields/0` or `supports/0` (#4043): how it is read
  (`KilnCMS.Backups.Destination.Answers`), and what a missing answer means to a
  save, a Test, retention's `prune_states/2` and `bin/backup prune`. The pass
  itself and the backup step are in `destination_retention_test.exs`, the
  Destinations tab in `backup_destinations_live_test.exs`.

  `async: false`: the installed adapters are VM-global application env.
  """
  use KilnCMS.DataCase, async: false

  import KilnCMS.Test.BackupSchedules, only: [platform_admin: 0]

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Destination, Retention}
  alias KilnCMS.Backups.Destination.Answers
  alias KilnCMS.Test.MuteDestinations
  alias KilnCMS.Test.MuteDestinations.{Chatty, Mute, Plugin, Twin}

  @moduletag :capture_log

  @kind "mute_test"
  @breaks [:sleep, :raise, :exit, :malformed]
  @prunes [:list, :delete]

  setup do
    MuteDestinations.install!([Mute, Chatty])
  end

  # `fun`'s answer, having taken less than `ms`.
  defp within(ms, fun) do
    {micros, result} = :timer.tc(fun)
    assert micros < ms * 1000, "took #{div(micros, 1000)} ms"
    result
  end

  defp create(kind \\ @kind, attrs \\ %{}) do
    %{
      name: "Plugin #{System.unique_integer([:positive])}",
      kind: kind,
      settings: %{"store" => "eu-1"}
    }
    |> Map.merge(attrs)
    |> Backups.create_backup_destination(actor: platform_admin())
  end

  defp save(row, attrs),
    do: Backups.update_backup_destination(row, attrs, actor: platform_admin())

  defp messages(%{errors: errors}), do: Enum.map_join(errors, "\n", & &1.message)

  defp row(kind \\ @kind),
    do: %{id: Ecto.UUID.generate(), kind: kind, settings: %{}, enabled: true, prune: true}

  defp subject(row),
    do: %Config{id: row.id, key: "dest:" <> row.id, kind: row.kind, settings: row.settings}

  describe "a missing answer is none of the others" do
    test "every callback answers: the control" do
      assert Destination.adapter(@kind) == {:ok, Mute}
      assert Destination.support(@kind, @prunes) == :yes
      assert Destination.support(@kind, [:teleport]) == :no
      assert Destination.support("gone_test", @prunes) == :no
      assert Destination.adapter("gone_test") == {:error, :not_installed}
      assert {:ok, [%{name: "store"}, %{name: "token"}]} = Destination.fields(@kind)
      assert Destination.label(@kind) == "The mute_test store"
      assert Destination.unread() == []
    end

    test "an adapter nothing has loaded yet is asked all the same" do
      for module <- [Mute, Plugin] do
        :code.purge(module)
        :code.delete(module)
      end

      assert Destination.support(@kind, @prunes) == :yes

      :code.purge(Mute)
      :code.delete(Mute)
      MuteDestinations.install!([])
      MuteDestinations.install_plugin!([Mute])
      assert Destination.support(@kind, @prunes) == :yes
    end

    test "supports/0: unanswered, never \"supports nothing\"" do
      for mode <- @breaks do
        MuteDestinations.mute!(Mute, :supports, mode)

        assert within(2_000, fn -> Destination.support(@kind, @prunes) end) == :unanswered,
               "#{mode}"

        refute Destination.supports?(@kind, @prunes)
        refute Destination.resumable?(%Config{kind: @kind})
        assert Destination.adapter(@kind) == {:ok, Mute}
        assert [%{module: Mute, callback: :supports}] = Destination.unread()
      end
    end

    test "kind/0: unanswered, never \"not installed\"" do
      for mode <- @breaks ++ [answer: nil, answer: :mute_test, answer: "Mute-Test"] do
        MuteDestinations.mute!(Mute, :kind, mode)
        assert Destination.adapter(@kind) == {:error, :plugin_unanswered}, inspect(mode)
        assert Destination.support(@kind, @prunes) == :unanswered
        assert Destination.fields(@kind) == {:error, :plugin_unanswered}
        assert Destination.label(@kind) == @kind
        assert Destination.location(%Config{kind: @kind}) == :timed_out
        assert Destination.call(%Config{kind: @kind}, :list, []) == {:error, :plugin_unanswered}
        assert [%{module: Mute, callback: :kind}] = Destination.unread()
      end

      assert MuteDestinations.did() == []
    end

    test "backup_destinations/0: every kind may be that plugin's" do
      MuteDestinations.install!([])
      MuteDestinations.install_plugin!([Mute])
      assert Destination.adapter(@kind) == {:ok, Mute}

      for mode <- @breaks ++ [answer: nil, answer: [nil], answer: ["x"], answer: [NotLoaded]] do
        MuteDestinations.mute!(Plugin, :backup_destinations, mode)
        assert Destination.adapter(@kind) == {:error, :plugin_unanswered}, inspect(mode)
        assert Destination.support(@kind, @prunes) == :unanswered
        assert [%{module: Plugin, callback: :backup_destinations}] = Destination.unread()
      end
    end

    test "a crash is named by its kind, without the message" do
      quoted = "the message"

      assert Answers.ask([
               fn -> raise quoted end,
               fn -> throw({:no, quoted}) end,
               fn -> exit({:no, quoted}) end
             ]) == [
               {:failed, "crashed (raised RuntimeError)"},
               {:failed, "crashed (throw: :no)"},
               {:failed, "crashed (exit: :no)"}
             ]
    end

    test "fields/0 and label/0 cost only themselves" do
      for mode <- @breaks do
        MuteDestinations.mute!(Mute, :fields, mode)
        MuteDestinations.mute!(Mute, :label, mode)
        assert {:error, _why} = Destination.fields(@kind)
        assert Destination.label(@kind) == @kind
        assert Destination.support(@kind, @prunes) == :yes
      end
    end
  end

  describe "an adapter listed after one that didn't answer" do
    setup do
      MuteDestinations.install!([Mute, Twin, Chatty])
    end

    test "gets no destination that may be the first one's, and prunes none, while it is late" do
      assert Destination.adapter(@kind) == {:ok, Mute}
      MuteDestinations.mute!(Mute, :kind, :sleep)

      for kind <- [@kind, "chatty_test"] do
        assert Destination.adapter(kind) == {:error, :plugin_unanswered}
        assert Destination.support(kind, @prunes) == :unanswered
        assert Destination.call(%Config{kind: kind}, :test, []) == {:error, :plugin_unanswered}
      end

      assert MuteDestinations.did() == []
    end

    test "is still sent to when the first one broke, as ever, but prunes nothing" do
      MuteDestinations.mute!(Mute, :kind, :raise)
      assert Destination.adapter("chatty_test") == {:ok, Chatty}
      assert Destination.support("chatty_test", @prunes) == :unanswered
    end

    test "never prunes the first one's destination by having its kind too" do
      for mode <- @breaks ++ [answer: nil] do
        MuteDestinations.mute!(Mute, :kind, mode)
        own = row()

        assert Retention.run_on_destination(System.tmp_dir!(), subject(own), []) ==
                 {:error, :plugin_unanswered},
               inspect(mode)
      end

      assert MuteDestinations.did() == []
    end

    test "one listed before is untouched" do
      MuteDestinations.mute!(Chatty, :kind, :sleep)
      assert Destination.adapter(@kind) == {:ok, Mute}
      assert Destination.support(@kind, @prunes) == :yes
    end
  end

  describe "how often a plugin is asked" do
    test "Kiln's own kinds ask none" do
      for callback <- [:kind, :label, :fields, :supports],
          do: MuteDestinations.mute!(Mute, callback, :sleep)

      for kind <- Destination.core_kinds() do
        assert {:ok, _module} = Destination.adapter(kind)
        assert Destination.support(kind, @prunes) == :yes
        assert {:ok, [_ | _]} = Destination.fields(kind)
        assert is_binary(Destination.label(kind))
      end

      assert MuteDestinations.asked() == []
    end

    test "once in a pass, missing answers included, and again by fresh/1" do
      MuteDestinations.mute!(Mute, :supports, :sleep)

      within(2_000, fn ->
        Answers.once(fn ->
          for _ <- 1..20, do: assert(Destination.support(@kind, @prunes) == :unanswered)
          MuteDestinations.mute!(Mute, :supports, nil)
          assert Destination.support(@kind, @prunes) == :unanswered
          assert Answers.fresh(fn -> Destination.support(@kind, @prunes) end) == :yes
          assert Destination.support(@kind, @prunes) == :unanswered
        end)
      end)

      assert Enum.count(MuteDestinations.asked(), &(&1 == {Mute, :supports})) == 2
      # Outside a pass nothing is kept.
      assert Destination.support(@kind, @prunes) == :yes
    end

    test "all at once: many blocking callbacks take one deadline" do
      for module <- [Mute, Chatty],
          callback <- [:label, :fields, :supports],
          do: MuteDestinations.mute!(module, callback, :sleep)

      assert length(within(1_500, fn -> Destination.unread() end)) == 6
    end

    test "the caller's locale is the plugin's" do
      Gettext.put_locale(KilnCMSWeb.Gettext, "fr")

      assert Answers.ask([fn -> {:ok, Gettext.get_locale(KilnCMSWeb.Gettext)} end]) == [
               {:ok, "fr"}
             ]
    end
  end

  describe "a save" do
    test "is refused while the kind or its fields can't be read, and stores nothing" do
      for callback <- [:kind, :fields],
          mode <- @breaks do
        MuteDestinations.mute!(Mute, callback, mode)
        assert {:error, error} = within(4_000, fn -> create() end)

        assert messages(error) =~ ~r/nothing was saved, try again|fields\/0 /,
               "#{callback} #{mode}"

        MuteDestinations.mute!(Mute, callback, nil)
      end

      assert Backups.list_backup_destinations!(actor: Backups.system()) == []
      assert MuteDestinations.did() == []
    end

    test "asks each callback once" do
      assert {:ok, _row} = create()
      asked = MuteDestinations.asked()
      assert asked == Enum.uniq(asked)
    end

    test "that enables, or gives settings or secrets, is refused; one that renames, disables " <>
           "or stops pruning asks nothing" do
      {:ok, row} = create()
      {:ok, off} = create(@kind, %{enabled: false})
      MuteDestinations.mute!(Mute, :kind, :sleep)
      MuteDestinations.asked()

      assert {:ok, row} = save(row, %{name: "Renamed", prune: false})
      assert {:ok, _row} = save(row, %{enabled: false})
      assert MuteDestinations.asked() == []

      for {row, attrs} <- [
            {off, %{enabled: true}},
            {off, %{settings: %{"store" => "eu-2"}}},
            {off, %{secrets: %{"token" => "t"}}}
          ] do
        assert {:error, error} = save(row, attrs)
        assert messages(error) =~ "a plugin didn't answer in time, or failed"
      end
    end

    test "of one of Kiln's own kinds asks no plugin" do
      MuteDestinations.mute!(Mute, :kind, :sleep)

      # Saved, or refused where rclone isn't installed: its own answer either way.
      case create("rclone", %{settings: %{"remote_name" => "r2", "path" => "kiln"}}) do
        {:ok, _row} -> :ok
        {:error, error} -> assert messages(error) =~ "rclone"
      end

      assert MuteDestinations.asked() == []
    end
  end

  test "a Test says why, and reaches nothing" do
    {:ok, row} = create()
    MuteDestinations.mute!(Mute, :kind, :sleep)
    MuteDestinations.did()

    assert {:ok, %{last_test_ok: false, last_test_error: error}} =
             Backups.test_destination(row.id, actor: platform_admin())

    assert error =~ "a plugin didn't answer in time"
    assert MuteDestinations.did() == []
  end

  describe "whether it is pruned" do
    test "blocked, never :unsupported, and never listed" do
      for callback <- [:kind, :supports], mode <- @breaks do
        MuteDestinations.mute!(Mute, callback, mode)
        own = row()

        assert Retention.prune_blocker(subject(own), [own], nil) == :plugin_unanswered,
               "#{callback} #{mode}"

        assert Retention.run_on_destination(System.tmp_dir!(), subject(own), []) ==
                 {:error, :plugin_unanswered}

        MuteDestinations.mute!(Mute, callback, nil)
      end

      assert MuteDestinations.did() == []
      assert Retention.describe(:plugin_unanswered) =~ "didn't say in time, or failed"
    end

    test "prune_states/2 waits for one deadline, not one per row, and only that plugin's rows " <>
           "are blocked" do
      MuteDestinations.install!([Chatty, Mute])
      MuteDestinations.mute!(Mute, :supports, :sleep)
      rows = [row("chatty_test") | for(_ <- 1..8, do: row())]

      states = within(1_500, fn -> Retention.prune_states(rows, env: nil, env_location: nil) end)

      assert Enum.map(states, &{&1.state, &1.reason}) ==
               [{:on, nil} | List.duplicate({:blocked, :plugin_unanswered}, 8)]
    end

    test "bin/backup prune reports it" do
      {:ok, _row} = create()
      MuteDestinations.mute!(Mute, :supports, :sleep)

      {_code, output} =
        within(5_000, fn ->
          KilnCMS.Backups.CLI.main(["prune", "--json"],
            retention: fn _dir, _opts ->
              {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
            end
          )
        end)

      assert %{"destinations" => [reported]} = Jason.decode!(IO.iodata_to_binary(output))

      assert %{"state" => "blocked", "reason_code" => "plugin_unanswered", "would_delete" => nil} =
               reported
    end
  end
end
