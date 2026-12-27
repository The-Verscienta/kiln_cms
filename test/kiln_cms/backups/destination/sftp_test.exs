defmodule KilnCMS.Backups.Destination.SftpTest do
  @moduledoc """
  The SFTP destination against a real SFTP server (#2222,
  `KilnCMS.Test.SftpServer`): copy, list, read back and delete; the host key
  checked before any credential is sent, and a changed one recorded once;
  the address rule on every call; symbolic links refused; and a call killed
  mid-way leaving no connection behind.

  `async: false`: it sets `BACKUP_SFTP_PRIVATE_HOSTS` (application env) and
  turns security alerts on, both VM-global.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :tmp_dir
  @moduletag :capture_log

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Destination
  alias KilnCMS.Backups.Destination.{Pass, Sftp}
  alias KilnCMS.Backups.Destination.Sftp.{Credentials, Files, Session, Target, Upload}
  alias KilnCMS.Backups.DestinationConfig
  alias KilnCMS.Security
  alias KilnCMS.Test.{BackupSchedules, SftpServer}

  @db "kiln-db-20260101-000000.dump"

  setup context do
    server = SftpServer.start!(Map.get(context, :server, []))
    previous = Application.get_env(:kiln_cms, Sftp, [])
    Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))

    on_exit(fn ->
      Application.put_env(:kiln_cms, Sftp, previous)
      SftpServer.stop(server)
    end)

    %{server: server}
  end

  defp config(server, overrides \\ %{}) do
    settings =
      Map.merge(
        %{
          "host" => "127.0.0.1",
          "port" => server.port,
          "username" => SftpServer.user(),
          "path" => "/backups/kiln",
          Sftp.algorithm_key() => server.type,
          Sftp.fingerprint_key() => server.fingerprint
        },
        Map.get(overrides, :settings, %{})
      )

    %Config{
      id: Map.get(overrides, :id),
      key: "dest:test",
      kind: "sftp",
      settings: settings,
      secrets: Map.get(overrides, :secrets, %{"password" => SftpServer.password()})
    }
  end

  defp local_file(dir, name, bytes) do
    path = Path.join(dir, name)
    data = :crypto.strong_rand_bytes(bytes)
    File.write!(path, data)
    sha = :crypto.hash(:sha256, data) |> Base.encode16(case: :lower)
    %{path: path, subdir: "db", name: name, bytes: bytes, sha256: sha}
  end

  defp remote(server, rel), do: Path.join([server.root, "backups/kiln", rel])

  defp auth_attempts do
    receive do
      {:sftp_auth, method, user} -> [{method, user} | auth_attempts()]
    after
      0 -> []
    end
  end

  defp writes do
    receive do
      {:sftp_write, bytes} -> [bytes | writes()]
    after
      0 -> []
    end
  end

  describe "files" do
    test "a file goes in under its name and comes back whole, with a password", %{
      server: server,
      tmp_dir: tmp
    } do
      file = local_file(tmp, @db, 3 * 1024 * 1024 + 17)
      config = config(server)

      assert :ok = Sftp.put(config, file, [])
      assert File.read!(remote(server, "db/" <> @db)) == File.read!(file.path)
      assert File.ls!(remote(server, "db")) == [@db]

      # OpenSSH's limits: no write over 128 KiB, and reads loop on the
      # server's short answers.
      assert Enum.max(writes()) <= Files.io_bytes()

      assert {:ok, [%{subdir: "db", name: @db, bytes: bytes, mtime: %DateTime{}}]} =
               Sftp.list(config)

      assert bytes == file.bytes

      to = Path.join(tmp, "back")
      assert :ok = Sftp.get(config, %{subdir: "db", name: @db}, to)
      assert File.read!(to) == File.read!(file.path)

      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})
      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})
      assert {:ok, []} = Sftp.list(config)
    end

    test "with a private key and no password", %{server: server, tmp_dir: tmp} do
      config = config(server, %{secrets: %{"private_key" => server.client_key}})
      file = local_file(tmp, @db, 1000)

      assert :ok = Sftp.put(config, file, [])
      assert {:publickey, "kiln"} in auth_attempts()
    end

    test "the very file already there is not sent again", %{server: server, tmp_dir: tmp} do
      file = local_file(tmp, @db, 200_000)
      config = config(server)

      assert :ok = Sftp.put(config, file, [])
      _ = writes()
      assert {:ok, :already_present} = Sftp.put(config, file, [])
      assert writes() == []

      # Same size, other bytes: replaced.
      File.write!(file.path, :crypto.strong_rand_bytes(200_000))

      changed = %{
        file
        | sha256: :crypto.hash(:sha256, File.read!(file.path)) |> Base.encode16(case: :lower)
      }

      assert :ok = Sftp.put(config, changed, [])
      assert File.read!(remote(server, "db/" <> @db)) == File.read!(file.path)
    end

    test "only whole backup files are listed", %{server: server} do
      File.mkdir_p!(remote(server, "db"))
      File.write!(remote(server, "db/" <> @db), "x")
      File.write!(remote(server, "db/" <> @db <> ".partial"), "x")
      File.write!(remote(server, "db/notes.txt"), "x")
      File.mkdir_p!(remote(server, "db/old-backups"))

      assert {:ok, [%{name: @db}]} = Sftp.list(config(server))
    end

    test "a folder with a backup's name fails the listing", %{server: server} do
      File.mkdir_p!(remote(server, "db/" <> @db))

      assert {:error, {:permanent, message}} = Sftp.list(config(server))
      assert message == "db/#{@db} on the server is not a regular file"
    end

    test "a missing subdirectory is an empty listing", %{server: server} do
      assert {:ok, []} = Sftp.list(config(server))
    end

    test "a file already gone counts as deleted only while its folder is there (#4041)", %{
      server: server,
      tmp_dir: tmp
    } do
      config = config(server)
      assert :ok = Sftp.put(config, local_file(tmp, @db, 10), [])

      # The file alone is missing: done.
      File.rm!(remote(server, "db/" <> @db))
      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})

      # The base folder was renamed under a running retention pass.
      File.rename!(remote(server, ""), remote(server, "") <> "-renamed")

      assert {:error, message} = Sftp.delete(config, %{subdir: "db", name: @db})

      assert message ==
               "the db folder is no longer on the server " <>
                 "(renamed, or its volume unmounted?), so db/#{@db} was not counted as deleted"
    end

    test "Test writes, reads back and removes its probe, and creates the path", %{server: server} do
      assert :ok = Sftp.test(config(server))
      assert File.ls!(remote(server, ".kiln-test")) == []
    end

    test "a hostile reference is refused before anything is contacted", %{server: server} do
      config = config(server)

      for {subdir, name} <- [{"../db", "x.dump"}, {"db", "../../etc/passwd"}, {"db", ".."}] do
        assert {:error, _} = Sftp.delete(config, %{subdir: subdir, name: name})
        assert {:error, _} = Sftp.get(config, %{subdir: subdir, name: name}, "/dev/null")
      end

      assert auth_attempts() == []
    end
  end

  describe "the host key" do
    test "unconfirmed, every call refuses before connecting", %{server: server, tmp_dir: tmp} do
      settings = %{Sftp.algorithm_key() => nil, Sftp.fingerprint_key() => nil}
      config = config(server, %{settings: settings})

      for result <- [
            Sftp.put(config, local_file(tmp, @db, 10), []),
            Sftp.list(config),
            Sftp.test(config)
          ] do
        assert {:error, {:permanent, message}} = result
        assert message =~ "confirm the server's host key first"
      end

      assert auth_attempts() == []
    end

    test "a changed key fails permanently, sends no credential and is recorded once", %{
      server: server
    } do
      alerts = Application.get_env(:kiln_cms, KilnCMS.Security.Alerts, [])
      Application.put_env(:kiln_cms, KilnCMS.Security.Alerts, Keyword.put(alerts, :enabled, true))
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Security.Alerts, alerts) end)

      row = stored_destination(server)
      trusted = "SHA256:" <> String.duplicate("Q", 43)
      config = config(server, %{id: row.id, settings: %{Sftp.fingerprint_key() => trusted}})

      assert {:error, {:permanent, message}} = Sftp.list(config)
      assert message =~ "host key changed"
      assert message =~ server.fingerprint
      assert message =~ trusted

      # Nothing reached the server's password check or its key check.
      assert auth_attempts() == []

      # A retrying caller doesn't flood the log.
      assert {:error, {:permanent, _}} = Sftp.test(config)

      assert [event] = events(:backup_destination_host_key_mismatch)
      assert event.target_id == row.id
      assert event.actor_id == nil

      assert event.metadata == %{
               "name" => row.name,
               "kind" => "sftp",
               "offered_fingerprint" => server.fingerprint,
               "trusted_fingerprint" => trusted
             }

      # One alert, in the destination's own window (#3201).
      assert %{rows: [[1, notice, scope]]} =
               KilnCMS.Repo.query!(
                 "SELECT count(*)::int, max(notice::text), max(scope) FROM security_alert_dispatches WHERE kind = 'backup_host_key_changed' AND channel = 'platform'"
               )

      assert scope == "backup_destination:" <> row.id

      # The alert names the destination, and links to the instance log,
      # where its event is.
      assert Jason.decode!(notice) == %{"destination" => row.name}

      [raw] =
        Enum.filter(
          KilnCMS.Test.SecurityAlerts.dispatches(),
          &(&1["kind"] == "backup_host_key_changed")
        )

      dispatch = %KilnCMS.Security.AlertDispatch{
        id: raw["id"],
        scope: raw["scope"],
        kind: raw["kind"],
        channel: :platform,
        org_id: raw["org_id"],
        window_index: raw["window_index"],
        window_started_at: utc(raw["window_started_at"]),
        window_ends_at: utc(raw["window_ends_at"]),
        notice: raw["notice"],
        inserted_at: utc(raw["inserted_at"])
      }

      %{data: data} = KilnCMS.Security.Changes.DeliverAlert.build_plan(dispatch, :alert)
      assert data.console_url =~ "/editor/instance-security-log"
      assert data.destination == row.name

      assert KilnCMS.Security.AlertText.headline(KilnCMS.Security.AlertText.details(data)) ==
               "A backup server's host key changed: #{row.name}"
    end

    test "a mismatch refuses even when the connection would ask a person", %{server: server} do
      # As if a wrapper dropped `user_interaction: false`: the key callback
      # answers an error, never `false`, so OTP never reaches its prompt.
      {:ok, socket} = :gen_tcp.connect({127, 0, 0, 1}, server.port, active: false)

      options = [
        user: ~c"kiln",
        password: String.to_charlist(SftpServer.password()),
        key_cb:
          {KilnCMS.Backups.Destination.Sftp.HostKey,
           mode: {:verify, server.type, "SHA256:" <> String.duplicate("Z", 43)},
           reply_to: self(),
           tag: make_ref()},
        silently_accept_hosts: false
      ]

      assert {:error, _reason} = :ssh.connect(socket, options, 5_000)
      assert auth_attempts() == []
    end

    test "a wrong password or an unknown key is permanent and says neither", %{server: server} do
      wrong = config(server, %{secrets: %{"password" => "wrong-password-xyz"}})
      assert {:error, {:permanent, message}} = Sftp.list(wrong)
      assert message == "the server refused the username and credentials"

      stranger = SftpServer.pem(SftpServer.ed25519())
      unknown = config(server, %{secrets: %{"private_key" => stranger}})
      assert {:error, {:permanent, message}} = Sftp.list(unknown)
      refute message =~ "PRIVATE"
    end

    test "the error Destination.call/4 answers carries no secret", %{server: server} do
      config = config(server, %{secrets: %{"password" => "wrong-password-xyz"}})
      assert {:error, reason} = Destination.call(config, :list, [], timeout: 20_000)
      refute inspect(reason) =~ "wrong-password-xyz"
    end
  end

  describe "where it may connect" do
    test "an unlisted loopback host is refused on every call", %{server: server} do
      Application.put_env(:kiln_cms, Sftp, private_hosts: [])

      assert {:error, {:permanent, message}} = Sftp.list(config(server))
      assert message =~ "BACKUP_SFTP_PRIVATE_HOSTS"
      assert auth_attempts() == []
    end

    test "a name that resolves somewhere private by now is refused", %{server: server} do
      safe_url = Application.get_env(:kiln_cms, KilnCMS.Webhooks.SafeUrl, [])

      resolver = fn _name -> {:ok, {:hostent, ~c"nas.example", [], :inet, 4, [{10, 0, 0, 9}]}} end

      Application.put_env(
        :kiln_cms,
        KilnCMS.Webhooks.SafeUrl,
        Keyword.merge(safe_url, resolve_dns: true, resolver: resolver)
      )

      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Webhooks.SafeUrl, safe_url) end)

      config = config(server, %{settings: %{"host" => "nas.example"}})
      assert {:error, {:permanent, message}} = Sftp.list(config)
      assert message =~ "private or loopback"
    end
  end

  describe "symbolic links" do
    test "a linked subdirectory is refused for list, put and delete", %{
      server: server,
      tmp_dir: tmp
    } do
      elsewhere = Path.join(server.root, "elsewhere")
      File.mkdir_p!(elsewhere)
      File.mkdir_p!(remote(server, ""))
      File.ln_s!(elsewhere, remote(server, "db"))
      config = config(server)

      assert {:error, {:permanent, message}} = Sftp.list(config)
      assert message =~ "symbolic link"
      assert {:error, {:permanent, _}} = Sftp.put(config, local_file(tmp, @db, 10), [])
      assert {:error, {:permanent, _}} = Sftp.delete(config, %{subdir: "db", name: @db})

      # Reading a file, or aborting an upload, through the link is refused too.
      File.write!(Path.join(elsewhere, @db), "not yours")
      partial = Path.join(elsewhere, @db <> ".0123456789abcdef.partial")
      File.write!(partial, "not yours")

      assert {:error, {:permanent, message}} =
               Sftp.get(config, %{subdir: "db", name: @db}, Path.join(tmp, "x"))

      assert message =~ "symbolic link"

      upload = %{subdir: "db", name: @db, checkpoint: %{"token" => "0123456789abcdef"}}
      assert {:error, {:permanent, _}} = Sftp.abort_upload(config, upload, [])
      assert File.exists?(partial)
      refute File.exists?(Path.join(tmp, "x"))
    end

    test "a linked backup file fails the listing, and is not read or deleted", %{
      server: server,
      tmp_dir: tmp
    } do
      target = Path.join(server.root, "secret.txt")
      File.write!(target, "not yours")
      File.mkdir_p!(remote(server, "db"))
      File.ln_s!(target, remote(server, "db/" <> @db))
      config = config(server)

      assert {:error, {:permanent, message}} = Sftp.list(config)
      assert message =~ "db/#{@db}"
      assert message =~ "symbolic link"

      assert {:error, {:permanent, _}} =
               Sftp.get(config, %{subdir: "db", name: @db}, Path.join(tmp, "x"))

      assert {:error, {:permanent, _}} = Sftp.delete(config, %{subdir: "db", name: @db})
      assert File.read!(target) == "not yours"
    end

    test "the operator's own base path may run through a link", %{server: server, tmp_dir: tmp} do
      real = Path.join(server.root, "volume1")
      File.mkdir_p!(real)
      File.ln_s!(real, Path.join(server.root, "backups"))

      assert :ok = Sftp.put(config(server), local_file(tmp, @db, 10), [])
      assert File.exists?(Path.join([real, "kiln/db", @db]))
    end
  end

  describe "the rename into place" do
    test "the file in place is removed only when the new one is still there, whole", %{
      server: server
    } do
      dir = remote(server, "db")
      File.mkdir_p!(dir)
      File.write!(Path.join(dir, @db), "old")
      File.write!(Path.join(dir, "x.partial"), "12345")

      target = %Target{
        host: "127.0.0.1",
        port: server.port,
        username: "kiln",
        segments: ["backups", "kiln"]
      }

      {:ok, credentials} =
        Credentials.from_secrets("kiln", %{"password" => SftpServer.password()})

      {:ok, session} = Session.open(target, credentials, {server.type, server.fingerprint})

      try do
        from = "/backups/kiln/db/x.partial"
        to = "/backups/kiln/db/" <> @db

        # Not the size it was written at: the old file stays.
        assert {:error, _} = Files.rename(session, from, to, 10, "db/" <> @db)
        assert File.read!(Path.join(dir, @db)) == "old"

        # Gone: the old file stays.
        assert {:error, _} =
                 Files.rename(session, "/backups/kiln/db/missing", to, 5, "db/" <> @db)

        assert File.read!(Path.join(dir, @db)) == "old"

        # Whole: replaced, on a server without posix-rename.
        assert :ok = Files.rename(session, from, to, 5, "db/" <> @db)
        assert File.read!(Path.join(dir, @db)) == "12345"
      after
        Session.close(session)
      end
    end
  end

  describe "a connection lost after the host key checked out" do
    @tag server: [drop_on_login: true]
    test "is worth retrying, and the recorded upload is kept", %{server: server, tmp_dir: tmp} do
      file = local_file(tmp, @db, 1000)
      token = "0123456789abcdef"
      dir = remote(server, "db")
      File.mkdir_p!(dir)
      partial = Path.join(dir, @db <> "." <> token <> ".partial")
      File.write!(partial, "half")

      test = self()

      resume = %Kiln.BackupDestination.Resume{
        checkpoint: %{"token" => token, "bytes_done" => 4},
        save: fn saved ->
          send(test, {:saved, saved})
          :ok
        end
      }

      assert {:error, reason} = Sftp.put(config(server), file, resume: resume)
      refute Destination.permanent?(reason)
      assert File.read!(partial) == "half"
    end
  end

  describe "the connection's lifetime" do
    @tag server: [write_delay_ms: 20]
    test "a call killed mid-upload leaves no connection open", %{server: server, tmp_dir: tmp} do
      before = active_connections()
      file = local_file(tmp, @db, 8 * 1024 * 1024)

      assert {:error, {:timeout, _call, 300}} =
               Destination.call(config(server), :put, [file, []], timeout: 300)

      assert eventually(fn -> active_connections() == before end)
    end

    test "a call killed during a stalled handshake leaves nothing open", %{server: server} do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)
      before = active_connections()
      config = config(server, %{settings: %{"port" => port}})

      caller = Task.async(fn -> Destination.call(config, :list, [], timeout: 300) end)
      {:ok, accepted} = :gen_tcp.accept(listen, 5_000)

      assert {:error, {:timeout, _call, 300}} = Task.await(caller, 5_000)

      # The guard closed the client's socket: the server side sees it go.
      assert eventually(fn -> match?({:error, :closed}, :gen_tcp.recv(accepted, 0, 100)) end)
      assert eventually(fn -> active_connections() == before end)
      :gen_tcp.close(listen)
    end

    test "neither the session nor the connection's state shows the private key", %{
      server: server
    } do
      pem = server.client_key
      target = %Target{host: "127.0.0.1", port: server.port, username: "kiln", segments: ["b"]}
      {:ok, credentials} = Credentials.from_secrets("kiln", %{"private_key" => pem})
      {:ok, key, _algorithms} = Credentials.private_key(pem)
      private_bytes = elem(key, 2)

      {:ok, session} = Session.open(target, credentials, {server.type, server.fingerprint})

      try do
        state =
          inspect(:sys.get_status(session.conn), limit: :infinity, printable_limit: :infinity)

        refute state =~ inspect(private_bytes, limit: :infinity)
        refute state =~ "PRIVATE KEY"
        refute inspect(session) =~ "PRIVATE"
        refute inspect(credentials) =~ "PRIVATE"
      after
        Session.close(session)
      end
    end
  end

  describe "a NAS share name with a space in the path (#3199)" do
    test "saves, then copies, lists, reads back, deletes and resumes there", %{
      server: server,
      tmp_dir: tmp
    } do
      admin = BackupSchedules.platform_admin()
      row = stored_destination(server, "/volume1/Backup Share/kiln")
      assert row.settings["path"] == "/volume1/Backup Share/kiln"

      {:ok, row} =
        Backups.trust_backup_destination_host_key(
          row,
          server.type,
          server.fingerprint,
          :scanned,
          %{previous_fingerprint: nil, scanned_for: Target.server(row.settings)},
          actor: admin
        )

      {:ok, config} = DestinationConfig.to_config(row)
      config = %{config | secrets: %{"password" => SftpServer.password()}}
      dir = Path.join([server.root, "volume1", "Backup Share", "kiln", "db"])

      file = local_file(tmp, @db, 300_000)
      assert :ok = Sftp.put(config, file, [])
      assert File.dir?(Path.join(server.root, "volume1/Backup Share"))
      assert File.read!(Path.join(dir, @db)) == File.read!(file.path)

      assert {:ok, [%{subdir: "db", name: @db, bytes: 300_000}]} = Sftp.list(config)

      to = Path.join(tmp, "back")
      assert :ok = Sftp.get(config, %{subdir: "db", name: @db}, to)
      assert File.read!(to) == File.read!(file.path)

      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})
      assert {:ok, []} = Sftp.list(config)

      # A resumed upload finds its partial under the spaced path and sends
      # only the rest.
      big = local_file(tmp, @db, 3 * 1024 * 1024 + 99)
      token = "0123456789abcdef"
      partial = Path.join(dir, Upload.token_partial(@db, token))
      File.write!(partial, binary_part(File.read!(big.path), 0, 2 * 1024 * 1024 + 7))
      _ = writes()

      resume = %Kiln.BackupDestination.Resume{
        checkpoint: %{"token" => token, "bytes_done" => 2 * 1024 * 1024 + 7},
        attempt: 2,
        save: fn _saved -> :ok end
      }

      assert :ok = Sftp.put(config, big, resume: resume)
      assert File.read!(Path.join(dir, @db)) == File.read!(big.path)
      refute File.exists?(partial)
      assert Enum.sum(writes()) == big.bytes - 2 * 1024 * 1024
    end

    test "a path saved with a trailing space is located without it", %{server: server} do
      row = stored_destination(server, "/a/kiln ")

      assert row.settings["path"] == "/a/kiln"
      assert {:sftp, "127.0.0.1", _port, "kiln", ["a", "kiln"]} = Target.location(row.settings)
    end

    test "climbing out of the path is still refused on save", %{server: server} do
      for path <- [
            "/backups/../etc",
            "/backups/./kiln",
            "/~/kiln",
            "/~root/kiln",
            "/backups\\..\\etc",
            "/backups/a\0b",
            "/backups/a\nb",
            "/backups/ lead",
            "/backups//kiln"
          ] do
        assert {:error, error} =
                 Backups.create_backup_destination(destination_attrs(server, path),
                   actor: BackupSchedules.platform_admin()
                 ),
               inspect(path)

        assert Exception.message(error) =~ "the path", inspect(path)
      end
    end
  end

  describe "Unicode letters in the path (#3426)" do
    @accented "/volume1/Sauvegardes Société"

    test "a path typed in NFD is stored in NFC, and backs up into a UTF-8 folder", %{
      server: server,
      tmp_dir: tmp
    } do
      nfd = :unicode.characters_to_nfd_binary(@accented)
      assert nfd != @accented

      row = stored_destination(server, nfd)
      assert row.settings["path"] == @accented
      config = trusted_config(server, row)

      file = local_file(tmp, @db, 1_000)
      assert :ok = Sftp.put(config, file, [])

      # OTP's client sent the name as UTF-8, NFC as stored: the very bytes
      # are on the server's disk.
      volume = Path.join(server.root, "volume1")
      assert SftpServer.raw_names(volume) == ["Sauvegardes Société"]

      dir = Path.join([volume, "Sauvegardes Société", "db"])
      assert File.read!(Path.join(dir, @db)) == File.read!(file.path)

      assert {:ok, [%{subdir: "db", name: @db, bytes: 1_000}]} = Sftp.list(config)

      to = Path.join(tmp, "back")
      assert :ok = Sftp.get(config, %{subdir: "db", name: @db}, to)
      assert File.read!(to) == File.read!(file.path)

      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})
      assert {:ok, []} = Sftp.list(config)
      assert :ok = Sftp.test(config)
    end

    test "the same path in the other composition is the same place, and refused", %{
      server: server
    } do
      stored_destination(server, @accented)

      assert {:error, error} =
               Backups.create_backup_destination(
                 destination_attrs(server, :unicode.characters_to_nfd_binary(@accented) <> "/x"),
                 actor: BackupSchedules.platform_admin()
               )

      assert Exception.message(error) =~ "inside another destination"
    end

    @tag server: [exact_names: true]
    test "a folder the server has in NFD is used, and no NFC twin is made", %{
      server: server,
      tmp_dir: tmp
    } do
      nfd = :unicode.characters_to_nfd_binary("Sauvegardes Société")
      File.mkdir_p!(Path.join([server.root, "volume1", nfd]))

      config = trusted_config(server, stored_destination(server, @accented <> "/kiln"))

      file = local_file(tmp, @db, 1_000)
      assert :ok = Sftp.put(config, file, [])

      volume = Path.join(server.root, "volume1")
      assert SftpServer.raw_names(volume) == [nfd]

      assert File.read!(Path.join([volume, nfd, "kiln", "db", @db])) == File.read!(file.path)
      assert {:ok, [%{name: @db}]} = Sftp.list(config)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db})
      assert {:ok, []} = Sftp.list(config)
    end

    @tag server: [exact_names: true]
    test "an ASCII or a missing folder is created as stored", %{server: server, tmp_dir: tmp} do
      config = trusted_config(server, stored_destination(server, "/volume1/Été/kiln"))

      assert :ok = Sftp.put(config, local_file(tmp, @db, 10), [])
      assert File.exists?(Path.join([server.root, "volume1", "Été", "kiln", "db", @db]))
    end

    # #3766: a parent the account can't list may hold another spelling unseen.
    @tag server: [exact_names: true, unlistable: %{"/volume1" => :eacces}]
    test "a missing folder whose parent can't be listed is refused, never made", %{
      server: server,
      tmp_dir: tmp
    } do
      volume = Path.join(server.root, "volume1")
      nfd = :unicode.characters_to_nfd_binary("Sauvegardes Société")
      File.mkdir_p!(Path.join(volume, nfd))
      config = trusted_config(server, stored_destination(server, @accented <> "/kiln"))
      ref = %{subdir: "db", name: @db}

      for result <- [
            Sftp.test(config),
            Sftp.put(config, local_file(tmp, @db, 10), []),
            Sftp.list(config),
            Sftp.get(config, ref, Path.join(tmp, "back")),
            Sftp.delete(config, ref)
          ] do
        assert {:error, {:permanent, message}} = result
        assert message =~ ~s(no folder "Sauvegardes Société" spelled as Kiln stores it)
        assert message =~ "let the account list that folder"
      end

      assert SftpServer.raw_names(volume) == [nfd]
    end

    @tag server: [exact_names: true, unlistable: %{"/volume1" => :eacces}]
    test "a folder there as stored needs no listing of its parent", %{
      server: server,
      tmp_dir: tmp
    } do
      File.mkdir_p!(Path.join([server.root, "volume1", "Sauvegardes Société"]))
      config = trusted_config(server, stored_destination(server, @accented <> "/kiln"))

      assert :ok = Sftp.test(config)
      assert :ok = Sftp.put(config, local_file(tmp, @db, 10), [])
      assert {:ok, [%{name: @db}]} = Sftp.list(config)
    end

    @tag server: [exact_names: true, unlistable: %{"/volume1" => :eacces}]
    test "a missing ASCII folder is still made, and its parent never listed", %{
      server: server,
      tmp_dir: tmp
    } do
      File.mkdir_p!(Path.join(server.root, "volume1"))
      config = trusted_config(server, stored_destination(server, "/volume1/kiln"))

      assert :ok = Sftp.put(config, local_file(tmp, @db, 10), [])
      assert File.exists?(Path.join([server.root, "volume1", "kiln", "db", @db]))
      refute Enum.any?(listed(), &String.ends_with?(&1, "/volume1"))
    end

    defp listed do
      receive do
        {:sftp_list, path} -> [path | listed()]
      after
        0 -> []
      end
    end

    # A server that answers a refused listing with a bare SFTP FAILURE.
    @tag server: [exact_names: true, unlistable: %{"/volume1" => :eio}]
    test "a listing that fails any other way makes nothing either, and may be retried", %{
      server: server
    } do
      File.mkdir_p!(Path.join(server.root, "volume1"))
      config = trusted_config(server, stored_destination(server, @accented))

      assert {:error, message} = Sftp.test(config)
      assert is_binary(message)
      assert message =~ "let the account list that folder"
      assert SftpServer.raw_names(Path.join(server.root, "volume1")) == []
    end

    test "an entry in another composition is picked, never two of them" do
      nfc = "Société"
      nfd = :unicode.characters_to_nfd_binary(nfc)

      assert Files.spelling(["other", nfd], nfc) == {:ok, nfd}
      assert Files.spelling([nfc], nfc) == {:ok, nfc}
      assert Files.spelling(["Societe", "société", <<0xFF>>], nfc) == :none

      assert {:error, {:permanent, message}} = Files.spelling([nfc, nfd], nfc)
      assert message =~ "differ only in Unicode composition"
    end
  end

  describe "a retention pass's list/2 and delete/3 (#3765)" do
    @base "/volume1/Sauvegardes Société/kiln"
    @nfc "Sauvegardes Société"

    defp stats do
      receive do
        {:sftp_stat, path} -> [path | stats()]
      after
        0 -> []
      end
    end

    # What the server was asked about the base's folders: `{stats, listings
    # of the folder that holds the one spelled otherwise}`. A listing of a
    # backup folder itself is the call's work, not a lookup.
    #
    # The stats are those that reach the server's file handler. OTP's SFTP
    # server looks a path up on its own file system first and answers a
    # missing one itself, so a stat of a spelling that is not there is
    # counted on macOS (APFS finds the folder by either composition, and the
    # handler then refuses it) and not on Linux. No test may assert an
    # absolute number that includes one.
    defp lookups do
      {length(stats()), Enum.count(listed(), &String.ends_with?(&1, "/volume1"))}
    end

    defp names(count),
      do: for(n <- 1..count, do: "kiln-db-2026010#{n}-000000.dump")

    # The base on the server in NFD, as macOS and some NAS software make it,
    # with `count` backups in it. Answers `{config, volume, nfd, names}`.
    defp nfd_base!(server, tmp, count) do
      volume = Path.join(server.root, "volume1")
      nfd = :unicode.characters_to_nfd_binary(@nfc)
      File.mkdir_p!(Path.join(volume, nfd))
      config = trusted_config(server, stored_destination(server, @base))

      names = names(count)
      for name <- names, do: assert(:ok = Sftp.put(config, local_file(tmp, name, 10), []))
      _sent = lookups()
      {config, volume, nfd, names}
    end

    # Renamed in two steps: a file system that treats both compositions as
    # one name (APFS) would take a direct rename for no change.
    defp respell!(volume, from, to) do
      File.rename!(Path.join(volume, from), Path.join(volume, "moving"))
      File.rename!(Path.join(volume, "moving"), Path.join(volume, to))
      assert SftpServer.raw_names(volume) == [to]
    end

    @tag server: [exact_names: true]
    test "the listing resolves the base once, and no delete asks again, however many", %{
      server: server,
      tmp_dir: tmp
    } do
      {config, volume, nfd, names} = nfd_base!(server, tmp, 4)

      # What one call costs without a pass: the folders of the base looked
      # at, and the parent of the one spelled otherwise listed.
      assert :ok = Sftp.delete(config, %{subdir: "db", name: "kiln-db-none.dump"})
      assert {stats, 1} = one_call = lookups()
      assert stats > 0

      pass = Pass.new()
      assert {:ok, listing} = Sftp.list(config, pass: pass)
      assert Enum.map(listing, & &1.name) == names
      assert lookups() == one_call

      for name <- names do
        assert :ok = Sftp.delete(config, %{subdir: "db", name: name}, pass: pass)
      end

      assert lookups() == {0, 0}
      assert File.ls!(Path.join([volume, nfd, "kiln", "db"])) == []
      assert SftpServer.raw_names(volume) == [nfd]
    end

    @tag server: [exact_names: true]
    test "a folder renamed between passes is found by the next", %{server: server, tmp_dir: tmp} do
      {config, volume, nfd, [first, second]} = nfd_base!(server, tmp, 2)

      one = Pass.new()
      assert {:ok, [_, _]} = Sftp.list(config, pass: one)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: first}, pass: one)
      Pass.close(one)

      respell!(volume, nfd, @nfc)

      two = Pass.new()
      assert {:ok, [%{name: ^second}]} = Sftp.list(config, pass: two)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: second}, pass: two)
      assert File.ls!(Path.join([volume, @nfc, "kiln", "db"])) == []

      # And back: a pass never starts from what an earlier one remembered.
      respell!(volume, @nfc, nfd)
      assert {:ok, []} = Sftp.list(config, pass: Pass.new())
      assert SftpServer.raw_names(volume) == [nfd]
    end

    @tag server: [exact_names: true]
    test "a folder renamed during a pass: the delete asks once more and finds the file", %{
      server: server,
      tmp_dir: tmp
    } do
      {config, volume, nfd, [first, second, third]} = nfd_base!(server, tmp, 3)

      pass = Pass.new()
      assert {:ok, [_, _, _]} = Sftp.list(config, pass: pass)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: first}, pass: pass)
      _so_far = lookups()

      respell!(volume, nfd, @nfc)

      # What one resolution costs now, by a call without a pass.
      assert :ok = Sftp.delete(config, %{subdir: "db", name: "kiln-db-none.dump"})
      assert {resolution, 0} = lookups()
      assert resolution > 0

      # One look at the remembered base, then one resolution. The look is at
      # a folder that is gone, so it is counted only where the server's file
      # system finds it under the other spelling (see `lookups/0`).
      assert :ok = Sftp.delete(config, %{subdir: "db", name: second}, pass: pass)
      assert {asked, 0} = lookups()
      assert asked in [resolution, resolution + 1]
      assert File.ls!(Path.join([volume, @nfc, "kiln", "db"])) == [third]

      # The new spelling is the one remembered now.
      assert :ok = Sftp.delete(config, %{subdir: "db", name: third}, pass: pass)
      assert lookups() == {0, 0}
      assert File.ls!(Path.join([volume, @nfc, "kiln", "db"])) == []
    end

    @tag server: [exact_names: true]
    test "a base gone mid-pass is an error: its files are never counted as deleted", %{
      server: server,
      tmp_dir: tmp
    } do
      {config, volume, nfd, [first]} = nfd_base!(server, tmp, 1)

      pass = Pass.new()
      assert {:ok, [_]} = Sftp.list(config, pass: pass)
      File.rename!(Path.join(volume, nfd), Path.join(volume, "unmounted"))

      assert {:error, message} = Sftp.delete(config, %{subdir: "db", name: first}, pass: pass)
      assert message =~ "no longer on the server"
      assert message =~ "was not counted as deleted"
      assert File.exists?(Path.join([volume, "unmounted", "kiln", "db", first]))
    end

    @tag server: [exact_names: true]
    test "a folder renamed and another put in its place mid-pass: the file is deleted where " <>
           "the path now leads, not passed off as gone",
         %{server: server, tmp_dir: tmp} do
      {config, volume, nfd, [first]} = nfd_base!(server, tmp, 1)

      pass = Pass.new()
      assert {:ok, [_]} = Sftp.list(config, pass: pass)

      respell!(volume, nfd, @nfc)
      File.mkdir_p(Path.join([volume, nfd, "kiln", "db"]))

      # Only a file system that tells the two compositions apart (Linux; not
      # macOS's APFS) can hold both folders, and only there is this the case.
      if length(SftpServer.raw_names(volume)) == 2 do
        assert :ok = Sftp.delete(config, %{subdir: "db", name: first}, pass: pass)
        refute File.exists?(Path.join([volume, @nfc, "kiln", "db", first]))
      end
    end

    @tag server: [exact_names: true]
    test "a pass holding anything but the stored path in another composition is ignored", %{
      server: server,
      tmp_dir: tmp
    } do
      {config, volume, nfd, [first, second, third]} = nfd_base!(server, tmp, 3)
      elsewhere = Path.join([server.root, "elsewhere", "db"])
      File.mkdir_p!(elsewhere)
      File.write!(Path.join(elsewhere, first), "another installation's")

      {:ok, target} = Target.parse(config.settings)
      key = {:sftp_base, target.host, target.port, target.username, target.segments}

      for {planted, name} <- [
            {["elsewhere"], first},
            {["volume1", "elsewhere", "kiln"], second},
            {:not_a_path, third}
          ] do
        pass = Pass.new()
        Pass.put(pass, key, planted)
        assert :ok = Sftp.delete(config, %{subdir: "db", name: name}, pass: pass)
        # Resolved afresh, as without a pass, and remembered right.
        assert Pass.get(pass, key) == {:ok, ["volume1", nfd, "kiln"]}
      end

      assert File.read!(Path.join(elsewhere, first)) == "another installation's"
      assert File.ls!(Path.join([volume, nfd, "kiln", "db"])) == []
    end

    test "an all-ASCII base is never looked up, and a pass that is gone changes nothing", %{
      server: server,
      tmp_dir: tmp
    } do
      config = config(server)
      assert :ok = Sftp.put(config, local_file(tmp, @db, 10), [])
      _sent = lookups()

      pass = Pass.new()
      assert {:ok, [%{name: @db}]} = Sftp.list(config, pass: pass)
      Pass.close(pass)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db}, pass: pass)
      assert :ok = Sftp.delete(config, %{subdir: "db", name: @db}, [])
      assert lookups() == {0, 0}
      assert File.ls!(remote(server, "db")) == []
    end

    test "delete/3 refuses a name that is not a backup's", %{server: server} do
      assert {:error, _reason} =
               Sftp.delete(config(server), %{subdir: "db", name: "../x"}, pass: Pass.new())

      assert lookups() == {0, 0}
    end
  end

  defp trusted_config(server, row) do
    {:ok, row} =
      Backups.trust_backup_destination_host_key(
        row,
        server.type,
        server.fingerprint,
        :scanned,
        %{previous_fingerprint: nil, scanned_for: Target.server(row.settings)},
        actor: BackupSchedules.platform_admin()
      )

    {:ok, config} = DestinationConfig.to_config(row)
    %{config | secrets: %{"password" => SftpServer.password()}}
  end

  # A raw row's timestamps are naive UTC.
  defp utc(%NaiveDateTime{} = at), do: DateTime.from_naive!(at, "Etc/UTC")

  defp active_connections, do: Supervisor.count_children(:sshc_sup).active

  defp eventually(fun, tries \\ 50) do
    cond do
      fun.() -> true
      tries == 0 -> false
      true -> Process.sleep(50) && eventually(fun, tries - 1)
    end
  end

  defp stored_destination(server, path \\ nil) do
    Backups.create_backup_destination!(
      destination_attrs(server, path || "/backups/#{System.unique_integer([:positive])}"),
      actor: BackupSchedules.platform_admin()
    )
  end

  defp destination_attrs(server, path) do
    %{
      name: "NAS #{System.unique_integer([:positive])}",
      kind: "sftp",
      enabled: false,
      settings: %{
        "host" => "127.0.0.1",
        "port" => server.port,
        "username" => "kiln",
        "path" => path
      },
      secrets: %{"password" => SftpServer.password()}
    }
  end

  defp events(type) do
    Security.list_instance_events!(actor: BackupSchedules.platform_admin(), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end
end
