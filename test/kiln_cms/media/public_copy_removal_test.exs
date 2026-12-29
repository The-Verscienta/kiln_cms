defmodule KilnCMS.Media.PublicCopyRemovalTest do
  @moduledoc """
  The public files an item used before it was restricted to an audience are
  deleted by a job queued with the restricting write
  (`KilnCMS.Media.PublicCopyRemoval`): it survives the process that restricted
  the item, retries a store that refuses, never deletes a file the row names,
  and says on the item, and to the site's admins, when a file is left.
  """
  # async: false — points `KilnCMS.Storage.Local` at temp directories and
  # swaps the storage adapter (`KilnCMS.Test.HookedStorage`) in the app env.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog

  # The failing deletes are logged on purpose.
  @moduletag :capture_log

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.Media
  alias KilnCMS.Media.PublicCopyRemoval
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.Link
  alias KilnCMS.Repo
  alias KilnCMS.Test.HookedStorage
  alias KilnCMSWeb.NotificationText

  setup do
    n = System.unique_integer([:positive])
    root = Path.join(System.tmp_dir!(), "kiln_pubcopy_#{n}")
    private_root = Path.join(System.tmp_dir!(), "kiln_pubcopy_priv_#{n}")
    File.mkdir_p!(root)
    File.mkdir_p!(private_root)

    Application.put_env(:kiln_cms, KilnCMS.Storage.Local,
      root: root,
      private_root: private_root,
      base_url: "/uploads"
    )

    on_exit(fn ->
      File.rm_rf!(root)
      File.rm_rf!(private_root)
      Application.delete_env(:kiln_cms, KilnCMS.Storage.Local)
    end)

    %{root: root, private_root: private_root}
  end

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "pubcopy-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp put(name, content) do
    key = KilnCMS.Storage.generate_key(name)
    src = Path.join(System.tmp_dir!(), "pubcopy_src_#{System.unique_integer([:positive])}")
    File.write!(src, content)
    {:ok, ^key} = KilnCMS.Storage.store(key, src)
    File.rm(src)
    key
  end

  defp document!(actor, attrs \\ %{}) do
    key = put("doc.pdf", "%PDF-1.7\nfake pdf bytes")

    CMS.create_media_item!(
      Map.merge(
        %{
          filename: "doc.pdf",
          content_type: "application/pdf",
          storage_key: key,
          url: KilnCMS.Storage.url(key)
        },
        attrs
      ),
      actor: actor
    )
  end

  defp video_with_poster!(actor) do
    key = put("clip.mp4", "fake mp4 bytes")
    poster_key = put("poster.jpg", "fake jpeg bytes")

    clip =
      CMS.create_media_item!(
        %{
          filename: "clip.mp4",
          content_type: "video/mp4",
          storage_key: key,
          url: KilnCMS.Storage.url(key),
          variants: %{
            "poster" => %{"key" => poster_key, "url" => KilnCMS.Storage.url(poster_key)}
          }
        },
        actor: actor
      )

    {clip, poster_key}
  end

  defp restrict!(item, actor),
    do: CMS.update_media_item!(item, %{audience: :member}, actor: actor)

  defp reload(item), do: CMS.get_media_item!(item.id, actor: Media.system())

  defp job_args(item, keys) do
    %{
      media_item_id: item.id,
      org_id: item.org_id,
      profile_id: item.storage_profile_id,
      filename: item.filename,
      keys: keys
    }
  end

  # For each insert of a job while `fun` runs: was it made in the transaction
  # that wrote the item's row, that is, after that write with no commit in
  # between? An insert from an `after_transaction` hook comes after the
  # action's commit and reports `false`. (Asking `Repo.in_transaction?/0` at
  # the insert would not tell: a unique job is inserted in a transaction of
  # its own wherever it is called from.)
  defp job_inserts_with_the_row_write(fun) do
    handler = "pubcopy-inserts-#{System.unique_integer([:positive])}"
    test = self()

    :ok =
      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          cond do
            query =~ ~r/^(UPDATE|DELETE FROM) "media_items"/ -> send(test, {handler, :row})
            query =~ ~r/INSERT INTO .*"oban_jobs"/ -> send(test, {handler, :job})
            query == "commit" -> send(test, {handler, :commit})
            true -> :ok
          end
        end,
        nil
      )

    try do
      fun.()
    after
      :telemetry.detach(handler)
    end

    {inserts, _open?} =
      handler
      |> collect_steps([])
      |> Enum.reduce({[], false}, fn
        :row, {inserts, _open?} -> {inserts, true}
        :commit, {inserts, _open?} -> {inserts, false}
        :job, {inserts, open?} -> {[open? | inserts], open?}
      end)

    Enum.reverse(inserts)
  end

  # From the first query `match?` accepts, no table is found: until the
  # transaction that query is in rolls back, which undoes a `SET LOCAL`.
  defp break_at(match?) do
    handler = "pubcopy-break-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler,
        [:kiln_cms, :repo, :query],
        fn _event, _measurements, %{query: query}, _config ->
          if match?.(query) do
            :telemetry.detach(handler)
            Repo.query!("SET LOCAL search_path TO pg_catalog")
          end
        end,
        nil
      )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp collect_steps(handler, acc) do
    receive do
      {^handler, step} -> collect_steps(handler, [step | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp trash!(item) do
    :ok = CMS.destroy_media_item(item, actor: user(:admin))
    [trashed] = CMS.list_trashed_media_items!(authorize?: false, query: [filter: [id: item.id]])
    trashed
  end

  defp notices(user) do
    user
    |> Notifications.recent(KilnCMS.Accounts.default_org_id(), 50)
    |> Enum.filter(&(&1.event == PublicCopyRemoval.event()))
  end

  describe "the job is queued by the write that restricts the item" do
    test "naming the public original", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key

      gated = restrict!(doc, actor)

      assert_enqueued(
        worker: PublicCopyRemoval,
        queue: :media,
        args: job_args(gated, [old_key])
      )

      # And the first try, after the commit, already deleted it.
      refute File.exists?(Path.join(root, old_key))
      assert gated.leftover_public_keys == nil
    end

    test "and a video's poster with it" do
      actor = user(:editor)
      {clip, poster_key} = video_with_poster!(actor)

      gated = restrict!(clip, actor)

      assert_enqueued(
        worker: PublicCopyRemoval,
        args: job_args(gated, [clip.storage_key, poster_key])
      )
    end

    # Not after it, from the process that happened to make the write: a node
    # that stops between the commit and the insert would leave no job.
    test "inside that write's transaction" do
      actor = user(:editor)
      doc = document!(actor)
      assert [true] = job_inserts_with_the_row_write(fn -> restrict!(doc, actor) end)
      assert_enqueued(worker: PublicCopyRemoval)
    end

    test "not by a refused restriction, an un-gate or an unrelated edit" do
      actor = user(:editor)
      key = put("photo.png", "fake png bytes")

      image =
        CMS.create_media_item!(
          %{filename: "photo.png", content_type: "image/png", storage_key: key, url: "/x"},
          actor: actor
        )

      assert {:error, _refused} = CMS.update_media_item(image, %{audience: :member}, actor: actor)
      refute_enqueued(worker: PublicCopyRemoval)

      doc = document!(actor)
      CMS.update_media_item!(doc, %{caption: "A caption"}, actor: actor)
      refute_enqueued(worker: PublicCopyRemoval)

      gated = restrict!(doc, actor)
      assert [_the_restriction] = all_enqueued(worker: PublicCopyRemoval)

      CMS.update_media_item!(gated, %{audience: :public}, actor: actor)
      assert [_the_restriction] = all_enqueued(worker: PublicCopyRemoval)
    end
  end

  describe "a store that refuses the delete" do
    test "leaves the job to retry, and the item says the file is still public", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      log = capture_log(fn -> send(self(), {:gated, restrict!(doc, actor)}) end)
      assert_received {:gated, gated}

      # The restriction itself stands, and the public file is still there.
      assert gated.audience == :member
      assert File.exists?(Path.join(root, old_key))
      assert log =~ "could not be deleted"
      assert log =~ "A queued job tries again"

      assert_enqueued(worker: PublicCopyRemoval, args: job_args(gated, [old_key]))

      log =
        capture_log(fn ->
          assert {:error, reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
          # A store's answer can name an account: not on the job's row.
          refute reason =~ "eacces"
        end)

      assert log =~ old_key
      assert log =~ "can still be fetched at its old address"
      assert reload(gated).leftover_public_keys == [old_key]
    end

    test "a later run deletes the file and clears the item", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert reload(doc).leftover_public_keys == [old_key]

      # The store is back.
      HookedStorage.install(%{})

      assert :ok = perform_job(PublicCopyRemoval, job_args(doc, [old_key]))
      refute File.exists?(Path.join(root, old_key))
      assert reload(doc).leftover_public_keys == nil
    end

    test "notes only the files that are left", %{root: root} do
      actor = user(:editor)
      {clip, poster_key} = video_with_poster!(actor)
      old_key = clip.storage_key

      HookedStorage.install(%{
        delete: {:before, fn key -> if key == poster_key, do: {:error, :eio} end}
      })

      gated = restrict!(clip, actor)

      assert {:error, _reason} =
               perform_job(PublicCopyRemoval, job_args(gated, [old_key, poster_key]))

      refute File.exists?(Path.join(root, old_key))
      assert File.exists?(Path.join(root, poster_key))
      assert reload(clip).leftover_public_keys == [poster_key]
    end

    # The Local adapter answers `:ok` for a file it can't see, and an unmounted
    # volume's files are back when it is.
    test "is also a public directory that looks unmounted", %{root: root} do
      actor = user(:editor)
      other = document!(actor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      # On the Local adapter itself, which is what has volumes: the first try
      # deleted the file, so this is one it did not get to.
      File.write!(Path.join(root, old_key), "left behind")

      # The volume goes: the directory is empty, and other items have files in it.
      held = for name <- File.ls!(root), do: {name, File.read!(Path.join(root, name))}
      for {name, _bytes} <- held, do: File.rm!(Path.join(root, name))

      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert reload(gated).leftover_public_keys == [old_key]

      # And comes back, with the file still on it.
      for {name, bytes} <- held, do: File.write!(Path.join(root, name), bytes)

      assert :ok = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      refute File.exists?(Path.join(root, old_key))
      assert File.exists?(Path.join(root, other.storage_key))
      assert reload(gated).leftover_public_keys == nil
    end

    test "on the last attempt, tells the site's admins and logs an error", %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      log =
        capture_log(fn ->
          gated = restrict!(doc, actor)

          # Not on an earlier attempt.
          assert {:error, _reason} =
                   perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 9)

          assert notices(admin) == []

          assert {:error, _reason} =
                   perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
        end)

      assert log =~ "could not be deleted after every attempt"
      assert log =~ old_key
      assert File.exists?(Path.join(root, old_key))
      assert reload(doc).leftover_public_keys == [old_key]

      assert [notice] = notices(admin)
      assert notice.content_type == "media_item"
      assert notice.content_id == doc.id
      assert notice.title == "doc.pdf"

      assert NotificationText.headline(notice) ==
               "A file's earlier public copy could not be deleted"

      assert NotificationText.excerpt(notice) =~ "can still be fetched at its old address"
      assert Link.editor_path(notice) == "/media?id=#{doc.id}"

      # The editor who restricted it is not an admin of the site.
      assert notices(actor) == []

      # A second exhausted round while the notice is unread adds no row.
      assert {:error, _reason} =
               perform_job(PublicCopyRemoval, job_args(doc, [old_key]), attempt: 10)

      assert [_one] = notices(admin)
    end

    # A click must not be a no-op that says it is trying: the job the item
    # already has may be hours from its next attempt.
    test "\"Try again\" brings a job that is waiting out its backoff forward to now" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert [waiting] = all_enqueued(worker: PublicCopyRemoval)
      later = DateTime.add(DateTime.utc_now(), 2 * 60 * 60, :second)

      for state <- ["retryable", "scheduled"] do
        Repo.update_all(from(j in Oban.Job, where: j.id == ^waiting.id),
          set: [state: state, scheduled_at: later]
        )

        assert :ok = PublicCopyRemoval.retry(reload(doc))

        # The same job, not a second one beside it, and due.
        assert [job] = Repo.all(from(j in Oban.Job, where: j.worker == ^waiting.worker))
        assert job.id == waiting.id
        assert job.state == state
        assert DateTime.compare(job.scheduled_at, DateTime.utc_now()) != :gt
      end
    end

    test "\"Try again\" queues a job when none is waiting, and one only" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert [first] = all_enqueued(worker: PublicCopyRemoval)

      # The job the restriction queued has given up: a click queues one, and
      # a second click none.
      Repo.update_all(from(j in Oban.Job, where: j.id == ^first.id), set: [state: "discarded"])

      assert :ok = PublicCopyRemoval.retry(reload(doc))
      assert :ok = PublicCopyRemoval.retry(reload(doc))
      assert [retry] = all_enqueued(worker: PublicCopyRemoval)
      assert retry.id != first.id
      assert retry.args["keys"] == [old_key]

      # Nothing left, nothing queued.
      assert :ok = PublicCopyRemoval.retry(%{reload(doc) | leftover_public_keys: nil})
      assert [_retry] = all_enqueued(worker: PublicCopyRemoval)
    end

    # A running job may be on its last attempt: it does not stand in for a
    # new one.
    test "\"Try again\" beside a job that is running queues a new one" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert [running] = all_enqueued(worker: PublicCopyRemoval)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^running.id), set: [state: "executing"])

      assert :ok = PublicCopyRemoval.retry(reload(doc))

      assert [new] = all_enqueued(worker: PublicCopyRemoval)
      assert new.id != running.id
      assert new.args["keys"] == [old_key]
    end

    # The supervisor the deletes run under is shared and bounded.
    test "is also one whose delete can't be started: the run goes on, and tells", %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")

      on_exit(fn ->
        for pid <- Task.Supervisor.children(KilnCMS.TaskSupervisor),
            do: Task.Supervisor.terminate_child(KilnCMS.TaskSupervisor, pid)
      end)

      fill = fn fill ->
        case Task.Supervisor.start_child(KilnCMS.TaskSupervisor, fn ->
               Process.sleep(:infinity)
             end) do
          {:ok, _pid} -> fill.(fill)
          {:error, :max_children} -> :ok
        end
      end

      fill.(fill)

      assert {:error, _reason} =
               perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)

      assert File.exists?(Path.join(root, old_key))
      assert reload(gated).leftover_public_keys == [old_key]
      assert [notice] = notices(admin)
      assert notice.details == %{"item" => "present"}
    end

    test "is also one that hangs: the delete is given up, and the row is not held", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")

      Application.put_env(:kiln_cms, PublicCopyRemoval, delete_timeout_ms: 50)
      on_exit(fn -> Application.delete_env(:kiln_cms, PublicCopyRemoval) end)
      HookedStorage.install(%{delete: fn -> Process.sleep(:infinity) end})

      {micros, result} =
        :timer.tc(fn -> perform_job(PublicCopyRemoval, job_args(gated, [old_key])) end)

      assert {:error, _reason} = result
      assert micros < 5_000_000
      assert File.exists?(Path.join(root, old_key))
      assert reload(gated).leftover_public_keys == [old_key]
    end

    test "the job's own time limit covers its deletes" do
      job = %Oban.Job{args: %{"keys" => ["a", "b"]}}

      assert PublicCopyRemoval.timeout(job) ==
               :timer.seconds(30) + 2 * PublicCopyRemoval.delete_timeout_ms()

      assert PublicCopyRemoval.delete_timeout_ms() == 15_000
    end

    test "is also a store client that raises, on the last attempt too", %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")
      HookedStorage.install(%{delete: fn -> raise "the client fell over" end})

      log =
        capture_log(fn ->
          assert {:error, _reason} =
                   perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
        end)

      assert log =~ "could not be deleted after every attempt"
      assert reload(gated).leftover_public_keys == [old_key]
      assert [_notice] = notices(admin)
    end

    test "on the last attempt for an item purged meanwhile, still tells the admins", %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")
      Repo.delete_all(from(m in KilnCMS.CMS.MediaItem, where: m.id == ^gated.id))
      HookedStorage.install(%{delete: {:error, :eacces}})

      log =
        capture_log(fn ->
          assert {:error, _reason} =
                   perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
        end)

      assert log =~ "could not be deleted after every attempt"
      assert log =~ old_key

      assert [notice] = notices(admin)
      assert notice.content_id == gated.id
      # The file's name, from the job: there is no row to read it from.
      assert notice.title == "doc.pdf"
      assert NotificationText.excerpt(notice) =~ "no longer in the media library"
      # Not a link to an item that is gone.
      assert Link.editor_path(notice) == "/media"
    end

    # A run that did not finish knows nothing of the item: the notice does
    # not say it left the library, and still links to it.
    test "on a last attempt that raises, tells the admins without calling the item gone",
         %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")

      # A public directory that is no path: looking at it raises.
      Application.put_env(:kiln_cms, KilnCMS.Storage.Local, root: 123, base_url: "/uploads")

      log =
        capture_log(fn ->
          assert_raise FunctionClauseError, fn ->
            perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
          end
        end)

      assert log =~ "it is not known whether the public files"
      assert log =~ old_key
      refute log =~ "could not be deleted after every attempt"
      assert File.exists?(Path.join(root, old_key))

      assert [notice] = notices(admin)
      assert notice.details == %{"item" => "unknown"}
      assert notice.title == "doc.pdf"
      assert NotificationText.excerpt(notice) =~ "could not confirm"
      refute NotificationText.excerpt(notice) =~ "no longer in the media library"
      assert Link.editor_path(notice) == "/media?id=#{gated.id}"
    end

    test "on the last attempt with the row unreadable, says it is not known what is left" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)

      log =
        capture_log(fn ->
          # No table is found from here on.
          Repo.query!("SET LOCAL search_path TO pg_catalog")

          # Wherever the first read is, the job fails: by its answer, or by
          # the raise of a read made before the row's.
          outcome =
            try do
              perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
            rescue
              error -> {:raised, error}
            end

          assert match?({:error, _reason}, outcome) or match?({:raised, _error}, outcome)

          Repo.query!("SET LOCAL search_path TO public")
        end)

      assert log =~ "it is not known whether the public files"
      assert log =~ old_key
      refute log =~ "could not be deleted after every attempt"
    end

    # The files are gone and only the row's note could not be changed: the
    # run says that, not that a delete failed or the row was unreadable.
    test "a run that deletes the files but can't record it says so", %{root: root} do
      admin = user(:admin)
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert reload(gated).leftover_public_keys == [old_key]

      # The delete works. Then the note's write finds no table: broken after
      # the second locking read of the run, which is that write's own.
      HookedStorage.install(%{})

      break_at(fn query ->
        if query =~ "FOR NO KEY UPDATE" do
          seen = Process.get(:pubcopy_locking_reads, 0) + 1
          Process.put(:pubcopy_locking_reads, seen)
          seen == 2
        else
          false
        end
      end)

      log =
        capture_log(fn ->
          assert {:error, "the files are deleted, but that could not be recorded on the item"} =
                   perform_job(PublicCopyRemoval, job_args(gated, [old_key]), attempt: 10)
        end)

      refute File.exists?(Path.join(root, old_key))
      assert log =~ "are deleted (#{old_key}), but that could not be recorded on the item"
      refute log =~ "could not be read"
      refute log =~ "could not be deleted"
      # Nothing is left, so there is nothing to tell the admins.
      assert notices(admin) == []

      # The next run finds the files gone and clears the note.
      HookedStorage.install(%{})
      assert :ok = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      assert reload(gated).leftover_public_keys == nil
    end
  end

  describe "what a run deletes" do
    test "a file that is already gone counts as deleted" do
      actor = user(:editor)
      doc = document!(actor)
      gated = restrict!(doc, actor)

      assert :ok = perform_job(PublicCopyRemoval, job_args(gated, [doc.storage_key]))
      assert reload(gated).leftover_public_keys == nil
    end

    test "never a file the row names: its original or one of its variants", %{root: root} do
      actor = user(:editor)
      {clip, poster_key} = video_with_poster!(actor)

      log =
        capture_log(fn ->
          assert :ok =
                   perform_job(PublicCopyRemoval, job_args(clip, [clip.storage_key, poster_key]))
        end)

      assert File.exists?(Path.join(root, clip.storage_key))
      assert File.exists?(Path.join(root, poster_key))
      assert log =~ "names the file #{clip.storage_key} again"
    end

    test "an item made public again keeps its file, and the old one still goes", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})

      gated = restrict!(doc, actor)
      public_again = CMS.update_media_item!(gated, %{audience: :public}, actor: actor)

      HookedStorage.install(%{})
      live_key = public_again.storage_key
      assert live_key != old_key

      # A job pointed at the live file as well deletes only the old one.
      assert :ok = perform_job(PublicCopyRemoval, job_args(doc, [old_key, live_key]))

      refute File.exists?(Path.join(root, old_key))
      assert File.exists?(Path.join(root, live_key))
    end

    test "the earlier public file of an item that has since been purged", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})
      gated = restrict!(doc, actor)
      HookedStorage.install(%{})

      Repo.delete_all(from(m in KilnCMS.CMS.MediaItem, where: m.id == ^gated.id))

      assert :ok = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      refute File.exists?(Path.join(root, old_key))
    end

    # A job's arguments are data in a table. Read by the site they name, a
    # row of another site would look like a purged one, and every key go.
    test "nothing when its arguments name another site than the row's", %{root: root} do
      actor = user(:editor)
      {clip, poster_key} = video_with_poster!(actor)
      other_org = KilnCMS.OrgFixtures.org("pubcopy-other").id

      log =
        capture_log(fn ->
          assert {:cancel, :arguments_do_not_match_row} =
                   perform_job(
                     PublicCopyRemoval,
                     %{job_args(clip, ["stray-key.pdf", poster_key]) | org_id: other_org}
                   )
        end)

      assert log =~ "arguments do not match media #{clip.id}"
      assert File.exists?(Path.join(root, poster_key))
      assert reload(clip).leftover_public_keys == nil
    end

    test "nothing when its arguments name another store than the row's", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      stray = put("stray.pdf", "not this job's")

      log =
        capture_log(fn ->
          assert {:cancel, :arguments_do_not_match_row} =
                   perform_job(
                     PublicCopyRemoval,
                     %{job_args(doc, [stray]) | profile_id: Ecto.UUID.generate()}
                   )
        end)

      assert log =~ "arguments do not match media #{doc.id}"
      assert File.exists?(Path.join(root, stray))
    end

    test "nothing for arguments it does not understand", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)

      assert {:cancel, :malformed_arguments} =
               perform_job(PublicCopyRemoval, %{
                 media_item_id: doc.id,
                 org_id: doc.org_id,
                 keys: [%{"key" => doc.storage_key}]
               })

      assert {:cancel, :malformed_arguments} =
               perform_job(PublicCopyRemoval, %{keys: [doc.storage_key]})

      assert File.exists?(Path.join(root, doc.storage_key))
    end
  end

  describe "purging an item with public files left" do
    test "queues their delete inside the purge's transaction, for any caller", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})
      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))

      # The restriction's own job is over, so the purge's is not a duplicate.
      Repo.update_all(from(j in Oban.Job, where: j.worker == "KilnCMS.Media.PublicCopyRemoval"),
        set: [state: "discarded"]
      )

      trashed = trash!(gated)
      assert trashed.leftover_public_keys == [old_key]

      assert [true] =
               job_inserts_with_the_row_write(fn ->
                 CMS.purge_media_item!(trashed, actor: user(:admin))
               end)

      assert [job] = all_enqueued(worker: PublicCopyRemoval)
      assert job.args["keys"] == [old_key]
      assert job.args["media_item_id"] == gated.id

      # And that job, with the row gone, deletes the file.
      HookedStorage.install(%{})
      assert :ok = perform_job(PublicCopyRemoval, job.args)
      refute File.exists?(Path.join(root, old_key))
    end

    # The item's own job may be running its last attempt as the row goes:
    # the purge does not count on it.
    test "queues them beside a job of the item that is running" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      HookedStorage.install(%{delete: {:error, :eacces}})
      gated = restrict!(doc, actor)
      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))

      assert [running] = all_enqueued(worker: PublicCopyRemoval)
      Repo.update_all(from(j in Oban.Job, where: j.id == ^running.id), set: [state: "executing"])

      CMS.purge_media_item!(trash!(gated), actor: user(:admin))

      assert [job] = all_enqueued(worker: PublicCopyRemoval)
      assert job.id != running.id
      assert job.args["keys"] == [old_key]
    end

    test "queues nothing for an item with none left" do
      actor = user(:editor)
      trashed = trash!(document!(actor))

      assert [] =
               job_inserts_with_the_row_write(fn ->
                 CMS.purge_media_item!(trashed, actor: user(:admin))
               end)

      refute_enqueued(worker: PublicCopyRemoval)
    end
  end

  describe "the note on the row is the media pipeline's alone" do
    test "no editor or admin sets or clears it" do
      editor = user(:editor)
      doc = document!(editor)

      for actor <- [editor, user(:admin), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.note_media_public_copies(doc, %{left: ["some-key"]}, actor: actor)
      end

      assert reload(doc).leftover_public_keys == nil

      assert {:ok, noted} =
               CMS.note_media_public_copies(doc, %{left: ["a", "b"]}, actor: Media.system())

      assert noted.leftover_public_keys == ["a", "b"]

      # Not through the editor's write either.
      assert {:error, _refused} =
               CMS.update_media_item(noted, %{leftover_public_keys: nil}, actor: editor)

      assert reload(doc).leftover_public_keys == ["a", "b"]
    end

    # A trashed item's earlier copy is as reachable as a live item's.
    test "is written to a trashed item too", %{root: root} do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      File.write!(Path.join(root, old_key), "left behind")
      trashed = trash!(gated)
      HookedStorage.install(%{delete: {:error, :eacces}})

      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))

      assert [%{leftover_public_keys: [^old_key]}] =
               CMS.list_trashed_media_items!(
                 authorize?: false,
                 query: [filter: [id: trashed.id]]
               )

      HookedStorage.install(%{})
      assert :ok = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))

      assert [%{leftover_public_keys: nil}] =
               CMS.list_trashed_media_items!(
                 authorize?: false,
                 query: [filter: [id: trashed.id]]
               )
    end

    # Two jobs of one item must not undo each other's note: a run that
    # failed could otherwise write its key back as left after a later run had
    # deleted the file and cleared it. So the note is written before the run
    # lets go of the row: no commit between the locking read and the write.
    test "is written under the lock the run deleted under" do
      actor = user(:editor)
      doc = document!(actor)
      old_key = doc.storage_key
      gated = restrict!(doc, actor)
      HookedStorage.install(%{delete: {:error, :eacces}})

      handler = "pubcopy-note-order-#{System.unique_integer([:positive])}"
      test = self()

      :ok =
        :telemetry.attach(
          handler,
          [:kiln_cms, :repo, :query],
          fn _event, _measurements, %{query: query}, _config ->
            cond do
              query =~ "FOR NO KEY UPDATE" -> send(test, {handler, :lock})
              query =~ ~s(UPDATE "media_items") -> send(test, {handler, :note})
              query == "commit" -> send(test, {handler, :commit})
              true -> :ok
            end
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler) end)

      assert {:error, _reason} = perform_job(PublicCopyRemoval, job_args(gated, [old_key]))
      :telemetry.detach(handler)

      steps = collect_steps(handler, [])
      assert :note in steps
      assert :commit in steps
      # From the run's first lock to its note, nothing is committed.
      between = steps |> Enum.drop_while(&(&1 != :lock)) |> Enum.take_while(&(&1 != :note))
      refute :commit in between

      assert reload(gated).leftover_public_keys == [old_key]
    end

    test "is merged with what the row holds, not with the caller's copy" do
      editor = user(:editor)
      doc = document!(editor)

      {:ok, _noted} = CMS.note_media_public_copies(doc, %{left: ["a"]}, actor: Media.system())

      # `doc` is from before that write.
      {:ok, noted} =
        CMS.note_media_public_copies(doc, %{left: ["b"], removed: ["c"]}, actor: Media.system())

      assert noted.leftover_public_keys == ["a", "b"]

      {:ok, cleared} =
        CMS.note_media_public_copies(doc, %{removed: ["a", "b"]}, actor: Media.system())

      assert cleared.leftover_public_keys == nil
    end
  end
end
