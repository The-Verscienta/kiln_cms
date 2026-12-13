defmodule KilnCMS.Backups.OperationHoldPoliciesTest do
  @moduledoc """
  Who may read and write `KilnCMS.Backups.OperationHold` (#2228).

  A platform admin reads the holds and releases a failed operation's; the
  `:backups` system actor makes every transition and reads what retention
  and the sweeper read; an admin of a site reads that site's holds, the
  status, stamp and operation only. Everyone else gets nothing: an org
  admin who is not a platform admin (the tenant-less `OrgAdmin` hazard),
  editors, viewers, an API key and anonymous, and a system actor of another
  subsystem. The platform admin is refused every transition, and the system
  actor the release, so a person is on every `backup_hold_released` event.
  """
  # `async: false`: one test swaps the release's recorder
  # (`Application.put_env`, VM-global) for one that fails.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.Test.OperationHolds

  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Backups.OperationHold
  alias KilnCMS.Security
  alias KilnCMS.SystemActor

  @moduletag :capture_log

  @stamp "20260301-000000"

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "hold-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp org_admin(org_id \\ KilnCMS.Accounts.default_org_id()) do
    viewer = user(:viewer)
    Ash.Seed.seed!(OrgMembership, %{organization_id: org_id, user_id: viewer.id, role: :admin})
    viewer
  end

  # An editor's API key, as `ApiKeyAuth` hands the actor over.
  defp api_key_actor do
    user(:editor)
    |> Ash.Resource.put_metadata(:using_api_key?, true)
    |> Ash.Resource.put_metadata(:api_key, %KilnCMS.Accounts.ApiKey{access: :read})
  end

  defp people, do: [user(:editor), user(:viewer), org_admin(), api_key_actor(), nil]

  defp sys, do: [actor: Backups.system()]

  # {name, fun(actor) -> result} for every transition, each on a fresh hold
  # in the status it moves from, so a refusal by the guard can't hide
  # whether the POLICY admitted the actor.
  defp transitions do
    [
      open: fn actor ->
        Backups.open_backup_operation_hold(%{operation: :delete_form}, actor: actor)
      end,
      adopt_chain: fn actor ->
        Backups.adopt_backup_operation_hold_chain(
          hold!(:waiting),
          %{chain_id: Ash.UUID.generate()},
          actor: actor
        )
      end,
      resolve: fn actor ->
        Backups.resolve_backup_operation_hold(hold!(:waiting), %{stamp: stamp!()}, actor: actor)
      end,
      fail_backup: fn actor ->
        Backups.fail_backup_operation_hold_backup(hold!(:waiting), %{error: "x"}, actor: actor)
      end,
      record_keep: fn actor ->
        Backups.record_backup_operation_hold_keep(
          hold!(:ready),
          %{keep_token: Keep.token(:hold)},
          actor: actor
        )
      end,
      start_operation: fn actor ->
        Backups.start_backup_operation_hold(token!(hold!(:ready)), actor: actor)
      end,
      succeed: fn actor ->
        Backups.succeed_backup_operation_hold(hold!(:running), actor: actor)
      end,
      fail_operation: fn actor ->
        Backups.fail_backup_operation_hold(hold!(:running), %{error: "x"}, actor: actor)
      end,
      abandon: fn actor ->
        Backups.abandon_backup_operation_hold(hold!(:ready), %{}, actor: actor)
      end,
      refuse: fn actor ->
        Backups.refuse_backup_operation_hold(hold!(:ready), %{error: "refused:x"}, actor: actor)
      end
    ]
  end

  defp system_reads(hold) do
    [
      by_id: fn actor ->
        with {:ok, one} <-
               Backups.get_backup_operation_hold(hold.id, actor: actor, authorize_with: :error),
             do: {:ok, List.wrap(one)}
      end,
      held_stamps: fn actor ->
        Backups.list_held_backup_stamps(actor: actor, authorize_with: :error)
      end,
      for_stamp: fn actor ->
        Backups.list_backup_operation_holds_for_stamp(@stamp,
          actor: actor,
          authorize_with: :error
        )
      end,
      open_holds: fn actor ->
        Backups.list_open_backup_operation_holds(actor: actor, authorize_with: :error)
      end
    ]
  end

  defp read_all(actor),
    do: Backups.list_backup_operation_holds(actor: actor, authorize_with: :error)

  describe "transitions" do
    test "the :backups system actor is admitted to every one" do
      for {action, call} <- transitions() do
        assert {:ok, %OperationHold{}} = call.(Backups.system()),
               "#{action} should admit :backups"
      end
    end

    test "a platform admin, people, an API key and anonymous are refused every one" do
      for actor <- [user(:admin) | people()], {action, call} <- transitions() do
        assert {:error, %Ash.Error.Forbidden{}} = call.(actor),
               "#{action} must refuse #{inspect(actor && actor.role)}"
      end
    end

    test "another subsystem's system actor is refused every one" do
      for {action, call} <- transitions() do
        assert {:error, %Ash.Error.Forbidden{}} = call.(SystemActor.new(:billing)),
               "#{action} must refuse :billing"
      end
    end

    test "each refuses a hold that is not in the status it moves from" do
      wrong = [
        adopt_chain:
          {:ready,
           &Backups.adopt_backup_operation_hold_chain(&1, %{chain_id: Ash.UUID.generate()}, sys())},
        resolve: {:ready, &Backups.resolve_backup_operation_hold(&1, %{stamp: @stamp}, sys())},
        fail_backup:
          {:running, &Backups.fail_backup_operation_hold_backup(&1, %{error: "x"}, sys())},
        record_keep:
          {:running,
           &Backups.record_backup_operation_hold_keep(&1, %{keep_token: Keep.token(:hold)}, sys())},
        start_operation: {:running, &Backups.start_backup_operation_hold(&1, sys())},
        succeed: {:ready, &Backups.succeed_backup_operation_hold(&1, sys())},
        fail_operation:
          {:operation_failed, &Backups.fail_backup_operation_hold(&1, %{error: "x"}, sys())},
        abandon: {:running, &Backups.abandon_backup_operation_hold(&1, %{}, sys())},
        # `succeed` takes an `:operation_failed` hold only when the sweeper
        # marked it stuck.
        succeed_failed: {:operation_failed, &Backups.succeed_backup_operation_hold(&1, sys())}
      ]

      for {action, {status, call}} <- wrong do
        hold = hold!(status)

        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
                 call.(hold),
               "#{action} must refuse a #{status} hold"

        assert [%{status: ^status}] =
                 Enum.filter(all(user(:admin)), &(&1.id == hold.id)),
               "#{action} changed a refused hold"
      end
    end

    test "there is no action or interface that takes over another hold's .keep" do
      actions = OperationHold |> Ash.Resource.Info.actions() |> Enum.map(& &1.name)
      refute :adopt_keep in actions
      refute function_exported?(Backups, :adopt_backup_operation_hold_keep, 3)

      # Every system-only transition is in the list the tests above go through.
      updates =
        for action <- Ash.Resource.Info.actions(OperationHold),
            action.type in [:create, :update, :destroy],
            do: action.name

      assert Enum.sort(updates) == Enum.sort([:release | Keyword.keys(transitions())])
    end

    test "a stale struct can't move a hold twice: the row as locked decides" do
      ready = token!(hold!(:ready))
      assert {:ok, %{status: :running}} = Backups.start_backup_operation_hold(ready, sys())

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.abandon_backup_operation_hold(ready, %{}, sys())
    end
  end

  describe "reads" do
    setup do
      %{hold: hold!(:operation_failed, @stamp)}
    end

    test "a platform admin reads the holds; nobody else does, the system actor included", %{
      hold: hold
    } do
      assert {:ok, [%{id: id}]} = read_all(user(:admin))
      assert id == hold.id

      for actor <- [Backups.system(), SystemActor.new(:billing) | people()] do
        assert {:error, %Ash.Error.Forbidden{}} = read_all(actor),
               "read must refuse #{inspect(actor)}"
      end
    end

    test "retention's and the sweeper's reads are the system actor's alone", %{hold: hold} do
      for {action, call} <- system_reads(hold) do
        assert {:ok, rows} = call.(Backups.system()), "#{action} should admit :backups"
        assert action == :open_holds or Enum.map(rows, & &1.id) == [hold.id]

        for actor <- [user(:admin), SystemActor.new(:billing) | people()] do
          assert {:error, %Ash.Error.Forbidden{}} = call.(actor),
                 "#{action} must refuse #{inspect(actor && Map.get(actor, :role))}"
        end
      end
    end

    test "an admin of a site reads that site's holds, the status, stamp and operation only" do
      org_id = KilnCMS.Accounts.default_org_id()
      mine = hold!(:operation_failed, stamp = stamp!(), %{org_id: org_id, detail: 3})
      other = KilnCMS.OrgFixtures.org("hold-other")
      _theirs = hold!(:ready, nil, %{org_id: other.id})

      assert {:ok, [row]} =
               Backups.list_org_backup_operation_holds(org_id,
                 actor: org_admin(org_id),
                 authorize_with: :error
               )

      assert row.id == mine.id
      assert row.status == :operation_failed
      assert row.stamp == stamp
      assert row.operation == :empty_trash

      for field <- attributes() -- [:id, :status, :stamp, :operation],
          do: assert(hidden?(Map.fetch!(row, field)), "the read gave #{field}")
    end

    # Filtered by a field it doesn't give, and sorted by another.
    test "the site read still finds that site's holds, newest first" do
      org_id = KilnCMS.Accounts.default_org_id()
      other = KilnCMS.OrgFixtures.org("hold-sorted")
      hold!(:ready, nil, %{org_id: other.id})

      [oldest, newest, middle] =
        for days <- [3, 1, 2] do
          hold = hold!(:ready, nil, %{org_id: org_id})
          backdate!(hold, [:inserted_at], days * 86_400)
          hold.id
        end

      for admin <- [org_admin(org_id), user(:admin)] do
        assert {:ok, rows} = Backups.list_org_backup_operation_holds(org_id, actor: admin)
        assert Enum.map(rows, & &1.id) == [newest, middle, oldest]
      end
    end

    defp attributes,
      do: OperationHold |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

    # Finding 10: a caller's own select used to be added to the read's.
    test "the site read gives nothing more to a caller that selects or loads it" do
      org_id = KilnCMS.Accounts.default_org_id()
      hold!(:operation_failed, nil, %{org_id: org_id, detail: 3})
      admin = org_admin(org_id)

      shown = [:id, :status, :stamp, :operation]
      attributes = OperationHold |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)
      hidden = attributes -- shown
      assert :keep_token in hidden and :error in hidden and :claim_started_at in hidden

      interface = fn opts ->
        Backups.list_org_backup_operation_holds(
          org_id,
          [actor: admin, authorize_with: :error] ++ opts
        )
      end

      reads = %{
        "a select" => interface.(query: [select: hidden]),
        "a query that selects" => interface.(query: Ash.Query.select(OperationHold, hidden)),
        "a load" => interface.(load: hidden),
        "a query that loads" => interface.(query: [load: hidden]),
        "a select after the read is built" =>
          OperationHold
          |> Ash.Query.for_read(:org_holds, %{organization_id: org_id}, actor: admin)
          |> Ash.Query.select(hidden)
          |> Ash.Query.load(hidden)
          |> Ash.read()
      }

      for {how, read} <- reads do
        case read do
          {:ok, [row]} ->
            for field <- hidden,
                do: assert(hidden?(Map.fetch!(row, field)), "#{how} gave #{field}")

            for field <- [:id, :status, :stamp, :operation],
                do: refute(match?(%Ash.NotLoaded{}, Map.fetch!(row, field)))

          {:error, _refused} ->
            :ok
        end
      end

      assert {:ok, [_row]} = reads["a select"]
      assert {:ok, [_row]} = reads["a select after the read is built"]
    end

    # `Ash.load` on a row the read gave doesn't run the read again, so its
    # select can't limit it: the field policy does.
    test "a row the site read gave can't be loaded with more, or filtered by it" do
      org_id = KilnCMS.Accounts.default_org_id()
      admin = org_admin(org_id)
      hold = hold!(:operation_failed, stamp!(), %{org_id: org_id, detail: 3})
      token = "kiln-keep:v1:hold:" <> String.duplicate("a", 32)

      Repo.update_all(
        from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id)),
        set: [keep_token: token, error: "swept:claim"]
      )

      assert {:ok, [row]} = Backups.list_org_backup_operation_holds(org_id, actor: admin)

      shown = [:id, :status, :stamp, :operation]
      attributes = OperationHold |> Ash.Resource.Info.attributes() |> Enum.map(& &1.name)

      for field <- attributes -- shown do
        case Ash.load(row, [field], actor: admin) do
          {:ok, loaded} ->
            # Never `inspect`ed here: the field may be the token.
            assert is_struct(Map.fetch!(loaded, field), Ash.ForbiddenField),
                   "Ash.load gave #{field}"

          {:error, %Ash.Error.Forbidden{}} ->
            :ok
        end
      end

      # Filters from outside (`filter_input`). One that server code writes
      # (`Ash.Query.filter`) is trusted by Ash, and no field policy limits it.
      for filter <- [%{keep_token: token}, %{detail: 3}, %{error: "swept:claim"}] do
        result =
          OperationHold
          |> Ash.Query.for_read(:org_holds, %{organization_id: org_id}, actor: admin)
          |> Ash.Query.filter_input(filter)
          |> Ash.read()

        refute match?({:ok, [_ | _]}, result), "a filter on #{inspect(Map.keys(filter))} matched"
      end
    end

    test "the token is the system's alone; a platform admin still reads the rest" do
      admin = user(:admin)
      hold = hold!(:operation_failed, stamp!(), %{detail: 3})
      token = "kiln-keep:v1:hold:" <> String.duplicate("b", 32)

      Repo.update_all(
        from(h in "backup_operation_holds", where: h.id == type(^hold.id, :binary_id)),
        set: [keep_token: token, error: "swept:claim"]
      )

      assert {:ok, read} = Backups.list_backup_operation_holds(actor: admin)
      assert %{detail: 3, error: "swept:claim"} = read = Enum.find(read, &(&1.id == hold.id))
      assert is_struct(read.keep_token, Ash.ForbiddenField)
      assert is_nil(read.keep_token.original_value)

      assert {:ok, loaded} = Ash.load(read, [:keep_token, :dir_id], actor: admin)
      assert hidden?(loaded.keep_token)
      refute hidden?(loaded.dir_id)

      assert {:ok, %{keep_token: ^token}} =
               Backups.get_backup_operation_hold(hold.id,
                 actor: Backups.system(),
                 authorize_with: :error
               )
    end

    # The field policies let a platform admin see these, so only the read's
    # own select leaves them out.
    test "the site read gives a platform admin no more than its own fields" do
      org_id = KilnCMS.Accounts.default_org_id()
      hold!(:operation_failed, nil, %{org_id: org_id, detail: 3})

      assert {:ok, [row]} =
               Backups.list_org_backup_operation_holds(org_id,
                 actor: user(:admin),
                 query: [select: [:detail, :error, :dir_id]]
               )

      for field <- attributes() -- [:id, :status, :stamp, :operation, :keep_token],
          do: assert(%Ash.NotLoaded{} = Map.fetch!(row, field), "the read gave #{field}")

      assert hidden?(row.keep_token)
    end

    # Not read, or refused, and either way without the value.
    defp hidden?(%Ash.NotLoaded{}), do: true
    defp hidden?(%Ash.ForbiddenField{original_value: nil}), do: true
    defp hidden?(_value), do: false

    # Through the read it needs `org_id`, which the read doesn't give, so Ash
    # refuses the load. Nothing in Kiln loads it. Onto a row the read gave,
    # the organization's own policies decide it, as they always did (it is
    # the one the reader named), and it brings no field of the hold.
    test "loading the site: refused through the read, and no field of the hold after it" do
      org_id = KilnCMS.Accounts.default_org_id()
      hold!(:ready, nil, %{org_id: org_id, detail: 3})

      for admin <- [org_admin(org_id), user(:admin)] do
        assert {:error, %Ash.Error.Invalid{}} =
                 Backups.list_org_backup_operation_holds(org_id,
                   actor: admin,
                   load: [:organization]
                 )
      end

      admin = org_admin(org_id)
      assert {:ok, [row]} = Backups.list_org_backup_operation_holds(org_id, actor: admin)

      case Ash.load(row, [:organization], actor: admin) do
        {:ok, loaded} ->
          for field <- attributes() -- [:id, :status, :stamp, :operation],
              do: assert(hidden?(Map.fetch!(loaded, field)), "the load gave #{field}")

          case loaded.organization do
            %KilnCMS.Accounts.Organization{id: id} -> assert id == org_id
            other -> assert hidden?(other) or is_nil(other)
          end

        {:error, _refused} ->
          :ok
      end
    end

    test "the site read refuses another site's admin, people, the system actors and anonymous" do
      org_id = KilnCMS.Accounts.default_org_id()
      other = KilnCMS.OrgFixtures.org("hold-elsewhere")

      for actor <- [
            org_admin(other.id),
            user(:editor),
            user(:viewer),
            api_key_actor(),
            Backups.system(),
            SystemActor.new(:billing),
            nil
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Backups.list_org_backup_operation_holds(org_id,
                   actor: actor,
                   authorize_with: :error
                 ),
               "org_holds must refuse #{inspect(actor)}"
      end
    end
  end

  describe "release" do
    setup do
      %{admin: user(:admin)}
    end

    test "a platform admin releases a failed operation's hold, audited in the instance log", %{
      admin: admin
    } do
      hold = hold!(:operation_failed, @stamp)

      assert {:ok, %{status: :released, finished_at: %DateTime{}}} =
               Backups.release_backup_operation_hold(hold, actor: admin)

      assert [event] = released_events()
      assert event.actor_id == admin.id
      assert event.target_type == "backup_operation_hold"
      assert event.target_id == hold.id
      assert event.metadata == %{"stamp" => @stamp, "operation" => "empty_trash"}
    end

    # What it means, or whether its operation is running, isn't known.
    test "a status this release doesn't know is refused, and changes nothing", %{admin: admin} do
      refute OperationHold.releasable?(%KilnCMS.Types.UnknownAtom{value: "operation_failed"})
      assert OperationHold.holding?(%KilnCMS.Types.UnknownAtom{value: "succeeded"})

      # The row as locked decides, so a struct that still says
      # `:operation_failed` gets no further than one that says what the row does.
      for status <- [:running, :operation_failed] do
        hold = hold!(status)
        force_status!(hold, "paused_by_newer_release")
        Repo.delete_all(Oban.Job)
        before = stored(hold)
        events = length(released_events())

        for struct <- [hold, Enum.find(all(admin), &(&1.id == hold.id))] do
          assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
                   Backups.release_backup_operation_hold(struct, actor: admin)
        end

        assert %{status: %KilnCMS.Types.UnknownAtom{value: "paused_by_newer_release"}} = before
        # Compared field by field, and never shown: one of them is the token.
        assert Map.drop(stored(hold), [:__meta__]) == Map.drop(before, [:__meta__]),
               "the refused release changed the row"

        assert length(released_events()) == events
        assert all_enqueued() == []
      end
    end

    test "no transition moves a hold in a status this release doesn't know" do
      calls = [
        &Backups.adopt_backup_operation_hold_chain(&1, %{chain_id: Ash.UUID.generate()}, sys()),
        &Backups.resolve_backup_operation_hold(&1, %{stamp: stamp!()}, sys()),
        &Backups.fail_backup_operation_hold_backup(&1, %{error: "x"}, sys()),
        &Backups.record_backup_operation_hold_keep(&1, %{keep_token: Keep.token(:hold)}, sys()),
        &Backups.start_backup_operation_hold(&1, %{allow_unpinned: true}, sys()),
        &Backups.succeed_backup_operation_hold(&1, sys()),
        &Backups.fail_backup_operation_hold(&1, %{error: "x"}, sys()),
        &Backups.fail_backup_operation_hold(&1, %{error: "swept:claim"}, sys()),
        &Backups.abandon_backup_operation_hold(&1, %{}, sys()),
        &Backups.refuse_backup_operation_hold(&1, %{error: "refused:x"}, sys()),
        &Backups.release_backup_operation_hold(&1, actor: user(:admin))
      ]

      # One action more than `:fail_operation`'s second call.
      assert length(calls) - 1 == length(transitions())

      for call <- calls do
        hold = token!(hold!(:ready))
        force_status!(hold, "paused_by_newer_release")
        assert {:error, %Ash.Error.Invalid{}} = call.(stored(hold))
        assert %{status: %KilnCMS.Types.UnknownAtom{}} = stored(hold)
      end
    end

    test "every other status is refused, and nothing is recorded", %{admin: admin} do
      for status <- [
            :waiting,
            :ready,
            :running,
            :succeeded,
            :backup_failed,
            :abandoned,
            :released
          ] do
        hold = hold!(status)
        before = length(released_events())

        assert {:error, %Ash.Error.Invalid{}} =
                 Backups.release_backup_operation_hold(hold, actor: admin),
               "release must refuse a #{status} hold"

        assert length(released_events()) == before
      end
    end

    test "nobody but a platform admin may release, the system actor included" do
      hold = hold!(:operation_failed, @stamp)

      for actor <- [Backups.system(), SystemActor.new(:billing) | people()] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Backups.release_backup_operation_hold(hold, actor: actor),
               "release must refuse #{inspect(actor)}"
      end

      assert released_events() == []
    end

    test "a release that can't be audited is rolled back", %{admin: admin} do
      original = Application.get_env(:kiln_cms, OperationHold, [])
      on_exit(fn -> Application.put_env(:kiln_cms, OperationHold, original) end)

      hold = hold!(:operation_failed, @stamp)

      for answer <- [{:error, :boom}, :skipped] do
        Application.put_env(:kiln_cms, OperationHold, recorder: fn _type, _opts -> answer end)

        assert {:error, _} = Backups.release_backup_operation_hold(hold, actor: admin)
        assert [%{status: :operation_failed}] = Enum.filter(all(admin), &(&1.id == hold.id))
      end
    end

    # An error can hold anything the write was given.
    test "a release that can't be audited logs the kind of error, never what it holds", %{
      admin: admin
    } do
      original = Application.get_env(:kiln_cms, OperationHold, [])
      level = Logger.level()

      on_exit(fn ->
        Application.put_env(:kiln_cms, OperationHold, original)
        Logger.configure(level: level)
      end)

      Logger.configure(level: :debug)
      secret = "not-for-the-log-" <> Base.encode16(:crypto.strong_rand_bytes(8))
      hold = hold!(:operation_failed)

      for {answer, said} <- [
            {{:error, %ArgumentError{message: secret}}, "(ArgumentError)"},
            {{:error,
              Ash.Error.Invalid.exception(
                errors: [Ash.Error.Changes.InvalidAttribute.exception(message: secret)]
              )}, "(Ash.Error.Invalid)"},
            {{:error, secret}, "(error)"},
            {{:error, {:refused, secret}}, "(error)"},
            {{:error, %{reason: secret}}, "(error)"},
            {{secret, secret}, "(error)"},
            {:skipped, "(skipped)"}
          ] do
        Application.put_env(:kiln_cms, OperationHold, recorder: fn _type, _opts -> answer end)

        log =
          ExUnit.CaptureLog.capture_log([level: :debug], fn ->
            assert {:error, error} = Backups.release_backup_operation_hold(hold, actor: admin)
            shown = inspect(error, limit: :infinity, printable_limit: :infinity, structs: false)
            refute shown =~ secret, said
            refute Exception.message(error) =~ secret, said
            send(self(), :checked)
          end)

        assert_received :checked
        assert log =~ "the backup_hold_released event wasn't recorded " <> said
        assert log =~ hold.id
        refute log =~ secret, said
        assert %{status: :operation_failed} = stored(hold)
      end
    end

    test "a release racing the operation's failure is decided by the row", %{admin: admin} do
      running = hold!(:running)

      # The release was asked for on a struct read while the operation still
      # ran: refused, and the failure that lands next is unaffected.
      assert {:error, %Ash.Error.Invalid{}} =
               Backups.release_backup_operation_hold(running, actor: admin)

      assert {:ok, failed} = Backups.fail_backup_operation_hold(running, %{error: "x"}, sys())

      assert {:ok, %{status: :released}} =
               Backups.release_backup_operation_hold(failed, actor: admin)

      # And the other way round: released first, the failure is refused.
      failed2 = hold!(:operation_failed)
      assert {:ok, _} = Backups.release_backup_operation_hold(failed2, actor: admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.fail_backup_operation_hold(failed2, %{}, sys())
    end
  end

  defp released_events do
    Security.list_instance_events!(actor: user(:admin), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_hold_released))
  end
end
