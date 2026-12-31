defmodule KilnCMSWeb.BackupLiveHoldsTest do
  @moduledoc """
  The Backups page and the backups held before an editor operation (#2228):
  a History badge on each held stamp, a strip listing what is held now, and
  a Release button, with a confirm step, on a failed operation's hold only.
  Releasing is audited; a socket that is no longer a platform admin's gets
  nothing.
  """
  # `async: false`: points the VM-wide backup directory at a temporary one.
  use KilnCMSWeb.ConnCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  @moduletag :capture_log

  import KilnCMS.Test.OperationHolds
  import Ecto.Query, only: [from: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Before, DirId, OperationHoldKeepWorker}
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMSWeb.BackupLive

  @password "password123456"
  @stamp "20260105-030000"

  setup do
    dir = Path.join(System.tmp_dir!(), "kiln_bkh_#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)

    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])

    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(original, enabled: true, dir: dir, media_dir: nil, keep_days: 14)
    )

    on_exit(fn ->
      File.rm_rf!(dir)
      Application.put_env(:kiln_cms, KilnCMS.Backups, original)
    end)

    import_run!(@stamp)

    admin = authed_user(:admin)
    %{dir: dir, admin: admin}
  end

  defp import_run!(stamp, at \\ ~U[2026-01-05 03:00:00.000000Z]) do
    Backups.import_run!(
      %{
        stamp: stamp,
        trigger: "pre-empty-trash",
        status: :succeeded,
        components: [:db],
        started_at: at,
        finished_at: DateTime.add(at, 5, :minute),
        artifacts: [%{kind: :db, name: "kiln-db-#{stamp}.dump", bytes: 10, verified: true}]
      },
      actor: Backups.system()
    )
  end

  defp authed_user(role) do
    email = "backup-hold-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp mount(conn, user) do
    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)

    {:ok, lv, _html} = live(conn, ~p"/editor/backups")
    await_page(lv)
    lv
  end

  defp await_page(lv) do
    KilnCMS.Test.Eventually.eventually(
      fn ->
        html = render_async(lv, 5_000)
        has_element?(lv, ~s|#backup-page[data-busy="false"]|) && html
      end,
      message: fn -> "the Backups page was still busy: #{render(lv)}" end
    )
  end

  defp released_events(admin) do
    Security.list_instance_events!(actor: admin, page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == :backup_hold_released))
  end

  test "a failed operation's hold: the badge, the strip, and Release with a confirm step",
       %{conn: conn, admin: admin} do
    hold = hold!(:operation_failed, @stamp)
    lv = mount(conn, admin)

    assert has_element?(
             lv,
             ~s|#backup-hold-#{hold.id}[data-status="operation_failed"]|,
             "Before Empty trash: held (operation failed)"
           )

    assert has_element?(lv, "#backup-holding-#{hold.id}", @stamp)

    button = ~s|#backup-hold-release-#{hold.id} button[phx-click="release_hold"]|
    assert has_element?(lv, button)
    assert lv |> element(button) |> render() =~ "data-confirm"

    lv |> element(button) |> render_click()

    assert render(lv) =~ "Hold released."
    refute has_element?(lv, button)
    refute has_element?(lv, "#backup-holding-#{hold.id}")
    assert has_element?(lv, ~s|#backup-hold-#{hold.id}[data-status="released"]|)

    assert [event] = released_events(admin)
    assert event.actor_id == admin.id
    assert event.metadata == %{"stamp" => @stamp, "operation" => "empty_trash"}
  end

  # From the click to the file, through the job the release queues.
  test "Release removes the hold's .keep, by a job for its directory", %{
    conn: conn,
    admin: admin,
    dir: dir
  } do
    {:ok, dir_id} = DirId.local(dir)

    for button_in <- ["backup-hold-release", "backup-holding-release"] do
      Repo.delete_all("backup_operation_holds")
      Repo.delete_all(Oban.Job)
      {:ok, running} = dir_id |> ready!(@stamp) |> Before.claim()
      {:ok, hold} = Before.fail(running, :raised)
      keep = Before.Keep.path(dir, @stamp)
      assert File.read!(keep) == running.keep_token

      lv = mount(conn, admin)
      lv |> element("##{button_in}-#{hold.id} button") |> render_click()
      assert render(lv) =~ "Hold released."

      assert [%{args: args, queue: "default"}] = all_enqueued(worker: OperationHoldKeepWorker)
      assert args == %{"op" => "release", "hold" => hold.id, "dir" => dir_id}
      assert File.exists?(keep)

      assert :ok = perform_job(OperationHoldKeepWorker, args)
      refute File.exists?(keep)
      assert File.exists?(Path.join([dir, "db", "kiln-db-#{@stamp}.dump"]))
    end
  end

  # History can't show these: the strip is the only place to release one.
  test "the strip says why and releases, for a hold whose run isn't on the page, or is nowhere",
       %{conn: conn, admin: admin} do
    # More runs than a page shows, all newer than this hold's.
    old = "20250105-030000"
    import_run!(old, ~U[2025-01-05 03:00:00.000000Z])

    for n <- 1..60 do
      at = DateTime.add(~U[2026-01-06 03:00:00.000000Z], n, :minute)
      import_run!(Backups.Artifact.stamp(at), at)
    end

    off_page = hold!(:operation_failed, old)
    no_run = token!(hold!(:ready, "20240105-030000"))
    sys = [actor: Backups.system()]
    no_run = Backups.fail_backup_operation_hold!(no_run, %{error: "swept:claim"}, sys)
    running = hold!(:running, "20220105-030000")

    lv = mount(conn, admin)
    refute has_element?(lv, "#backup-holding-release-#{running.id}")
    assert has_element?(lv, "#backup-holding-#{running.id}")

    confirm =
      "Release this hold? The backup then ages out like any other, and its .keep marker is " <>
        "removed. Keep it if you may still need to restore what the operation deleted."

    for {hold, why} <- [
          {off_page, "the operation it was taken for reported a failure"},
          {no_run, "Kiln can't tell whether it ran"}
        ] do
      refute has_element?(lv, "#backup-hold-#{hold.id}")
      refute has_element?(lv, "#backup-hold-release-#{hold.id}")

      strip = "#backup-holds #backup-holding-release-#{hold.id}"
      assert has_element?(lv, ~s|#{strip} [data-role="release-why"]|, why)
      button = element(lv, ~s|#{strip} button[phx-click="release_hold"]|, "Release")

      assert [^confirm] =
               button
               |> render()
               |> LazyHTML.from_fragment()
               |> LazyHTML.attribute("data-confirm")

      render_click(button)
      assert render(lv) =~ "Hold released."
      refute has_element?(lv, "#backup-holding-#{hold.id}")
      assert %{status: :released} = stored(hold)
    end

    assert length(released_events(admin)) == 2
  end

  test "a status this release doesn't know: held, with no Release anywhere, whatever is sent",
       %{conn: conn, admin: admin} do
    # One in History and the strip, one in the strip alone. One more fails
    # before the page loads, and moves to such a status while it is open.
    other = "20260106-030000"
    import_run!(other)
    here = hold!(:running, @stamp)
    nowhere = hold!(:operation_failed, "20230105-030000")
    for hold <- [here, nowhere], do: force_status!(hold, "paused_by_newer_release")
    moved = hold!(:operation_failed, other)
    Repo.delete_all(Oban.Job)

    lv = mount(conn, admin)

    assert has_element?(
             lv,
             ~s|#backup-hold-#{here.id}[data-status="paused_by_newer_release"]|,
             "held (status from a newer release)"
           )

    # Shown as one that holds.
    assert has_element?(lv, "#backup-hold-#{here.id}.text-warning-ink")

    for hold <- [here, nowhere] do
      line = "#backup-holding-#{hold.id}"
      assert has_element?(lv, line, "held (status from a newer release)")
      refute has_element?(lv, "#{line} button")
      refute has_element?(lv, "#backup-hold-release-#{hold.id}")
      refute has_element?(lv, "#backup-holding-release-#{hold.id}")
      refute has_element?(lv, ~s|[phx-click="release_hold"][phx-value-id="#{hold.id}"]|)
      text = lv |> element(line) |> render()
      refute text =~ "didn't finish"
      refute text =~ "failed"
    end

    # The button the page still shows, and events no button sends.
    button = element(lv, "#backup-hold-release-#{moved.id} button")
    assert render(button) =~ "Release"
    force_status!(moved, "paused_by_newer_release")
    assert render_click(button) =~ "That hold can&#39;t be released."

    for hold <- [here, nowhere, moved],
        do:
          assert(render_click(lv, "release_hold", %{"id" => hold.id}) =~ "can&#39;t be released")

    refute has_element?(lv, ~s|[phx-click="release_hold"]|)

    for hold <- [here, nowhere, moved] do
      assert %KilnCMS.Types.UnknownAtom{value: "paused_by_newer_release"} = stored(hold).status
      assert has_element?(lv, "#backup-holding-#{hold.id}")
    end

    assert released_events(admin) == []
    assert all_enqueued(worker: OperationHoldKeepWorker) == []
  end

  test "on the page and in the strip at once, a hold's two Release buttons are two elements",
       %{conn: conn, admin: admin} do
    hold = hold!(:operation_failed, @stamp)
    lv = mount(conn, admin)

    for id <- ["backup-hold-release-#{hold.id}", "backup-holding-release-#{hold.id}"],
        do: assert(has_element?(lv, "##{id} button"))

    ids = lv |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("[id]")
    ids = ids |> LazyHTML.attribute("id") |> Enum.filter(&(&1 =~ hold.id))
    assert length(ids) == 4
    assert Enum.uniq(ids) == ids

    # Either releases it, as the same admin.
    lv |> element("#backup-holding-release-#{hold.id} button") |> render_click()
    assert has_element?(lv, ~s|#backup-hold-#{hold.id}[data-status="released"]|)
    refute has_element?(lv, "#backup-hold-release-#{hold.id}")
    assert [%{actor_id: actor_id}] = released_events(admin)
    assert actor_id == admin.id
  end

  test "a hold that isn't releasable gets a badge and no Release", %{conn: conn, admin: admin} do
    other = "20260106-030000"
    import_run!(other)
    running = hold!(:running, @stamp, %{operation: :delete_form})
    done = hold!(:succeeded, other)
    lv = mount(conn, admin)

    assert has_element?(
             lv,
             "#backup-hold-#{running.id}",
             "Before deleting a form: held (operation running)"
           )

    assert has_element?(lv, "#backup-hold-#{done.id}", "operation succeeded")
    refute has_element?(lv, ~s|[phx-click="release_hold"]|)

    # Only the holding one is in the strip.
    assert has_element?(lv, "#backup-holding-#{running.id}")
    refute has_element?(lv, "#backup-holding-#{done.id}")
  end

  test "an interrupted claim: the outcome is unknown, never \"never started\", and releasable",
       %{conn: conn, admin: admin} do
    hold = token!(hold!(:ready, @stamp))
    sys = [actor: Backups.system()]
    Backups.fail_backup_operation_hold!(hold, %{error: "swept:claim"}, sys)
    lv = mount(conn, admin)

    assert has_element?(
             lv,
             ~s|#backup-hold-#{hold.id}[data-status="operation_failed"]|,
             "Before Empty trash: held (outcome unknown)"
           )

    assert has_element?(lv, "#backup-holding-#{hold.id}", "held (outcome unknown)")

    assert has_element?(
             lv,
             ~s|#backup-hold-release-#{hold.id} [data-role="release-why"]|,
             "Kiln can't tell whether it ran"
           )

    page = render(lv)
    refute page =~ "never started"
    refute page =~ "not started"

    lv |> element(~s|#backup-hold-release-#{hold.id} button|) |> render_click()
    assert has_element?(lv, ~s|#backup-hold-#{hold.id}[data-status="released"]|)
  end

  test "a hold being claimed isn't \"not started\" either; one never claimed is",
       %{conn: conn, admin: admin} do
    other = "20260106-030000"
    import_run!(other)
    claimed = token!(hold!(:ready, @stamp))
    ready = hold!(:ready, other)
    lv = mount(conn, admin)

    assert has_element?(lv, "#backup-hold-#{claimed.id}", "held (operation starting)")
    assert has_element?(lv, "#backup-hold-#{ready.id}", "held (operation not started)")
  end

  test "the socket never has a hold's token, or any field the page doesn't show",
       %{conn: conn, admin: admin} do
    other = "20260106-030000"
    import_run!(other)
    failed = hold!(:operation_failed, @stamp, %{detail: 3})
    running = hold!(:running, other, %{detail: 3})

    tokens =
      for hold <- [failed, running] do
        %{keep_token: token} = stored(hold)
        assert is_binary(token)
        token |> String.split(":") |> List.last()
      end

    lv = mount(conn, admin)
    %{holds: holds, holding: holding} = assigns(lv)
    shown = holding ++ List.flatten(Map.values(holds))
    assert length(shown) == 4

    for hold <- shown,
        field <- [:keep_token, :detail, :dir_id, :run_id, :chain_id, :org_id],
        do: assert(%Ash.NotLoaded{} = Map.fetch!(hold, field), "#{field} was read")

    refute_tokens(lv, tokens)
    lv |> element(~s|#backup-hold-release-#{failed.id} button|) |> render_click()
    assert has_element?(lv, ~s|#backup-hold-#{failed.id}[data-status="released"]|)
    refute_tokens(lv, tokens)
  end

  defp assigns(lv), do: :sys.get_state(lv.pid).socket.assigns

  # `structs: false`: a sensitive field is redacted when a struct is
  # inspected, and would hide here.
  defp refute_tokens(lv, tokens) do
    state =
      inspect(:sys.get_state(lv.pid),
        limit: :infinity,
        printable_limit: :infinity,
        structs: false
      )

    assert state =~ "operation_failed" or state =~ "released"
    for token <- tokens, do: refute(state =~ token)
  end

  describe "holds that can't be read" do
    # Every field the page reads loads whatever is stored in it, so no row
    # can fail one read and not the other: the page's `read_holds:` does.
    # History's query is a list, and the strip's an `Ash.Query`.
    setup do
      original = Application.get_env(:kiln_cms, BackupLive, [])
      on_exit(fn -> Application.put_env(:kiln_cms, BackupLive, original) end)
    end

    defp fail_read!(which) do
      Application.put_env(:kiln_cms, BackupLive,
        read_holds: fn opts ->
          if which == if(is_list(opts[:query]), do: :history, else: :strip),
            do: {:error, Ash.Error.Unknown.exception([])},
            else: Backups.list_backup_operation_holds(opts)
        end
      )
    end

    defp mend_reads!, do: Application.put_env(:kiln_cms, BackupLive, [])

    # Reads everything again, with a flash of its own.
    defp refresh!(lv) do
      render_click(lv, "release_hold", %{"id" => Ash.UUID.generate()})
      await_page(lv)
    end

    # What `.hold` a schedule's keep rules, or a hold, put on the set.
    defp hold_marker!(dir, stamp) do
      db = Path.join(dir, "db")
      File.mkdir_p!(db)
      File.write!(Path.join(db, "kiln-db-#{stamp}.dump"), "0123456789")
      File.write!(Path.join(db, Backups.Artifact.hold_name(stamp)), "")
    end

    @notice "#backup-holds-unread"
    @by_schedule ~s|[data-role="held"]|

    test "either read failing says so for as long as it lasts, and never blames a schedule",
         %{conn: conn, admin: admin, dir: dir} do
      hold_marker!(dir, @stamp)

      for which <- [:history, :strip] do
        Repo.delete_all("backup_operation_holds")
        hold = hold!(:running, @stamp)
        fail_read!(which)

        lv = mount(conn, admin)
        assert has_element?(lv, @notice, "couldn't be read")
        assert has_element?(lv, @notice, "may still be held")
        # It is this hold's marker, not a schedule's.
        refute has_element?(lv, @by_schedule), "#{which}"
        refute has_element?(lv, "#backup-holds")

        # The history is still there.
        assert has_element?(lv, ~s|[data-role="trigger"]|, "Before Empty trash")
        refute render(lv) =~ "Couldn&#39;t load the backup history"

        # Not a flash: reading again, or closing one, doesn't take it away.
        refresh!(lv)
        render_click(lv, "lv:clear-flash", %{})
        assert has_element?(lv, @notice), "#{which}"
        refute has_element?(lv, @by_schedule), "#{which}"

        # The next good read does, and shows what there is.
        mend_reads!()
        refresh!(lv)
        refute has_element?(lv, @notice)
        assert has_element?(lv, "#backup-holding-#{hold.id}")
        refute has_element?(lv, @by_schedule)

        # One that fails again brings it back, and takes the old answer away.
        fail_read!(which)
        refresh!(lv)
        assert has_element?(lv, @notice), "#{which}"
        refute has_element?(lv, "#backup-holding-#{hold.id}")
        refute has_element?(lv, "#backup-hold-#{hold.id}")
        refute has_element?(lv, @by_schedule), "#{which}"

        # With no hold, a good read says whose marker it is again.
        Repo.delete_all("backup_operation_holds")
        mend_reads!()
        refresh!(lv)
        refute has_element?(lv, @notice)
        assert has_element?(lv, @by_schedule), "#{which}"
      end
    end

    # A component no release knows fails every read of its run.
    test "a history that can't be read doesn't take the holds away", %{conn: conn, admin: admin} do
      hold = hold!(:operation_failed, @stamp)
      Repo.update_all("backup_runs", set: [components: ["no_such_component_#{hold.id}"]])

      lv = mount(conn, admin)
      assert render(lv) =~ "Couldn&#39;t load the backup history"
      assert has_element?(lv, "#backup-holding-release-#{hold.id}")
      refute has_element?(lv, @notice)

      fail_read!(:strip)
      refresh!(lv)
      assert has_element?(lv, @notice)
      refute has_element?(lv, "#backup-holding-#{hold.id}")
    end

    test "with every read working there is no notice, whatever is held", %{
      conn: conn,
      admin: admin
    } do
      lv = mount(conn, admin)
      refute has_element?(lv, @notice)
      hold!(:running, @stamp)
      refresh!(lv)
      refute has_element?(lv, @notice)
      assert has_element?(lv, "#backup-holds")
    end
  end

  test "with nothing held there is no strip", %{conn: conn, admin: admin} do
    hold!(:succeeded, @stamp)
    lv = mount(conn, admin)
    refute has_element?(lv, "#backup-holds")
  end

  test "the trigger names the operation", %{conn: conn, admin: admin} do
    lv = mount(conn, admin)
    assert has_element?(lv, ~s|[data-role="trigger"]|, "Before Empty trash")
  end

  test "a socket that is no longer a platform admin's releases nothing" do
    hold = hold!(:operation_failed, @stamp)

    for user <- [
          %{role: :editor},
          %{
            role: :editor,
            granted_role: :admin,
            granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
          }
        ] do
      socket = %Phoenix.LiveView.Socket{assigns: %{__changed__: %{}, current_user: user}}

      assert {:noreply, socket} =
               BackupLive.handle_event("release_hold", %{"id" => hold.id}, socket)

      assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = socket.redirected
    end

    admin = authed_user(:admin)
    assert [%{status: :operation_failed}] = Enum.filter(all(admin), &(&1.id == hold.id))
    assert released_events(admin) == []
  end

  test "a hold nothing reported an end for: never \"didn't finish\", and check before releasing",
       %{conn: conn, admin: admin} do
    hold = hold!(:running, @stamp)
    sys = [actor: Backups.system()]
    Backups.fail_backup_operation_hold!(hold, %{error: "swept:stuck"}, sys)
    lv = mount(conn, admin)

    assert has_element?(lv, "#backup-hold-#{hold.id}", "held (no end reported)")
    why = ~s|#backup-hold-release-#{hold.id} [data-role="release-why"]|
    assert has_element?(lv, why, "may have finished or may still be running")
    assert has_element?(lv, why, "Check whether it ran before you release")
    refute lv |> element("#backup-hold-release-#{hold.id}") |> render() =~ "didn't finish"
  end

  test "a hold whose job was killed mid-operation (swept:killed): says so, with Release",
       %{conn: conn, admin: admin} do
    hold = hold!(:running, @stamp)
    Backups.fail_backup_operation_hold!(hold, %{error: "swept:killed"}, actor: Backups.system())
    lv = mount(conn, admin)

    assert has_element?(lv, "#backup-hold-#{hold.id}", "held (its job was stopped)")
    why = ~s|#backup-hold-release-#{hold.id} [data-role="release-why"]|

    assert has_element?(
             lv,
             why,
             "was stopped (a deploy, or its time limit) while it was deleting"
           )

    assert has_element?(lv, ~s|#backup-hold-release-#{hold.id} button[phx-click="release_hold"]|)
  end

  test "a hold its job refused before the operation started: ended, saying why, no Release",
       %{conn: conn, admin: admin} do
    hold = token!(hold!(:ready, @stamp))
    {:ok, _refused} = Before.refuse(hold, :not_an_admin)
    lv = mount(conn, admin)

    assert has_element?(
             lv,
             ~s|#backup-hold-#{hold.id}[data-status="abandoned"]|,
             "operation refused before it started (not_an_admin)"
           )

    refute has_element?(lv, "#backup-holding-#{hold.id}")
    refute has_element?(lv, ~s|[phx-click="release_hold"]|)
  end

  describe "Waiting on a backup (#3839)" do
    alias KilnCMS.Backups.Before.OperationWorker

    defp queue_delete!(org, form, actor) do
      {:ok, job} =
        Oban.insert(
          OperationWorker.new(%{
            "operation" => "delete_form",
            "org_id" => org.id,
            "actor_id" => actor.id,
            "ref" => Ash.UUID.generate(),
            "form_id" => form.id,
            "detail" => 1,
            "was_active" => true
          })
        )

      job
    end

    test "lists every site's operations, with site and form names and where each is",
         %{conn: conn, admin: admin} do
      org = KilnCMS.Accounts.default_org()
      form = KilnCMS.FormFixtures.form!(%{name: "Volunteer signup"}, actor: admin)
      queued = queue_delete!(org, form, admin)

      {:ok, trash} =
        Oban.insert(
          OperationWorker.new(%{
            "operation" => "empty_trash",
            "org_id" => org.id,
            "actor_id" => admin.id,
            "ref" => Ash.UUID.generate(),
            "cutoff" => DateTime.to_iso8601(DateTime.utc_now())
          })
        )

      # The trash job is waiting for its backup: executing, with a hold.
      Repo.update_all(
        from(j in Oban.Job, where: j.id == ^trash.id),
        set: [state: "executing", attempted_at: DateTime.utc_now()]
      )

      hold!(:waiting, nil, %{operation_ref: trash.args["ref"], org_id: org.id})

      lv = mount(conn, admin)
      row = "#backup-operation-#{queued.args["ref"]}"

      assert has_element?(lv, "#backup-operations h2", "Waiting on a backup")
      assert has_element?(lv, row, org.name)
      assert has_element?(lv, row, "Deleting the form Volunteer signup")
      assert has_element?(lv, ~s|#{row} [data-role="state"]|, "queued")

      trash_row = "#backup-operation-#{trash.args["ref"]}"
      assert has_element?(lv, trash_row, "Empty trash")
      assert has_element?(lv, ~s|#{trash_row} [data-role="state"]|, "waiting for its backup")
      assert has_element?(lv, trash_row, "started ")
    end

    test "a killed job, and none at all: no section", %{conn: conn, admin: admin} do
      org = KilnCMS.Accounts.default_org()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      job = queue_delete!(org, form, admin)

      Repo.update_all(
        from(j in Oban.Job, where: j.id == ^job.id),
        set: [
          state: "executing",
          attempted_at: DateTime.add(DateTime.utc_now(), -151 * 60, :second)
        ]
      )

      lv = mount(conn, admin)
      refute has_element?(lv, "#backup-operations")
    end

    test "the list follows on its own tick", %{conn: conn, admin: admin} do
      previous = Application.get_env(:kiln_cms, BackupLive, [])
      Application.put_env(:kiln_cms, BackupLive, Keyword.put(previous, :operations_poll_ms, 20))
      on_exit(fn -> Application.put_env(:kiln_cms, BackupLive, previous) end)

      org = KilnCMS.Accounts.default_org()
      form = KilnCMS.FormFixtures.form!(%{}, actor: admin)
      job = queue_delete!(org, form, admin)
      lv = mount(conn, admin)
      assert has_element?(lv, "#backup-operation-#{job.args["ref"]}")

      Repo.update_all(from(j in Oban.Job, where: j.id == ^job.id),
        set: [state: "completed"]
      )

      KilnCMS.Test.Eventually.eventually(fn -> not has_element?(lv, "#backup-operations") end,
        message: "completed operation remained visible after polling"
      )
    end
  end
end
