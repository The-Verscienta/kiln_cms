defmodule KilnCMS.Backups.DestinationConfigTest do
  @moduledoc """
  A stored backup destination (#2220): what a save accepts and refuses, how
  its secrets are kept, what the audit log and the pipeline see of it, and
  its Test.

  `async: false`: the key rotation cases swap the endpoint's
  `secret_key_base`, and the Local and env-remote cases set
  `:local_destination_roots` and `:rclone_remote` in the `KilnCMS.Backups`
  application env. All VM-global.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.Test.BackupDestinations
  import KilnCMS.Test.BackupSchedules

  alias Kiln.BackupDestination.Config
  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Destination, DestinationConfig}
  alias KilnCMS.Keys.{Reencrypt, Vault}
  alias KilnCMS.Security

  @secret "fake-secret-token-123"
  @other_secret "second-secret-value-456"
  @old "old-secret-key-base-" <> String.duplicate("o", 64)
  @new "new-secret-key-base-" <> String.duplicate("n", 64)

  setup do
    backups = Application.get_env(:kiln_cms, Backups, [])
    endpoint = Application.get_env(:kiln_cms, KilnCMSWeb.Endpoint)
    vault = Application.get_env(:kiln_cms, Vault)

    on_exit(fn ->
      Application.put_env(:kiln_cms, Backups, backups)
      Application.put_env(:kiln_cms, KilnCMSWeb.Endpoint, endpoint)

      if vault,
        do: Application.put_env(:kiln_cms, Vault, vault),
        else: Application.delete_env(:kiln_cms, Vault)
    end)

    :ok
  end

  defp backups_env(key, value) do
    Application.put_env(
      :kiln_cms,
      Backups,
      Keyword.put(Application.get_env(:kiln_cms, Backups, []), key, value)
    )
  end

  defp use_secret(secret) do
    endpoint = Application.get_env(:kiln_cms, KilnCMSWeb.Endpoint)

    Application.put_env(
      :kiln_cms,
      KilnCMSWeb.Endpoint,
      Keyword.put(endpoint, :secret_key_base, secret)
    )

    Application.put_env(:kiln_cms, Vault, previous_secret_key_bases: [])
  end

  # A directory listed in BACKUP_LOCAL_DESTINATION_ROOTS, under the test's
  # own tmp dir (the system tmp dir is reached through a symlink on macOS).
  defp local_root(tmp) do
    root = Path.join(tmp, "root")
    File.mkdir_p!(root)
    backups_env(:dir, Path.join(tmp, "backups"))
    backups_env(:local_destination_roots, [root])
    root
  end

  # Every error's message with its vars filled in, as the form shows it.
  defp messages(%{errors: errors}) do
    Enum.map_join(errors, "\n", fn error ->
      Enum.reduce(Map.get(error, :vars) || [], Map.get(error, :message) || "", fn {key, value},
                                                                                  acc ->
        String.replace(acc, "%{#{key}}", to_string(value))
      end)
    end)
  end

  defp local(path, attrs \\ %{}) do
    Backups.create_backup_destination(
      Map.merge(
        %{
          name: "Local #{System.unique_integer([:positive])}",
          kind: "local",
          settings: %{"path" => path}
        },
        attrs
      ),
      actor: platform_admin()
    )
  end

  defp stored_ciphertext(id) do
    %{rows: [[value]]} =
      KilnCMS.Repo.query!("SELECT secrets_encrypted FROM backup_destinations WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])

    value
  end

  defp events(type) do
    Security.list_instance_events!(actor: platform_admin(), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  defp resolve(d),
    do:
      Destination.resolve(%{
        "key" => DestinationConfig.key(d),
        "id" => d.id,
        "kind" => d.kind,
        "source" => "db"
      })

  describe "secrets" do
    test "are stored encrypted and resolve to the adapter's config" do
      d = destination!()

      refute stored_ciphertext(d.id) =~ @secret
      assert {:ok, %Config{secrets: %{"token" => @secret}, key: key}} = resolve(d)
      assert key == "dest:" <> d.id
    end

    test "never appear in inspect, the audit metadata, error messages or the log" do
      admin = platform_admin()

      log =
        capture_log(fn ->
          d = destination!(%{}, admin)
          refute inspect(d) =~ @secret
          refute inspect(Backups.get_backup_destination!(d.id, actor: admin)) =~ @secret

          {:ok, d} =
            Backups.update_backup_destination(d, %{secrets: %{"token" => @other_secret}},
              actor: admin
            )

          refute inspect(d) =~ @other_secret

          # The adapter refuses the save, naming the secret, literally and as
          # `token=…`; the error the admin sees has neither.
          assert {:error, error} =
                   Backups.update_backup_destination(
                     d,
                     %{settings: %{"mode" => "fail"}, secrets: %{"token" => @secret}},
                     actor: admin
                   )

          refute messages(error) =~ @secret
          refute Exception.message(error) =~ @secret
          refute Exception.message(error) =~ @secret
          refute inspect(error) =~ @secret
          assert messages(error) =~ "the store refused ***"

          # A failed Test, the same.
          {:ok, d} =
            Backups.update_backup_destination(
              d,
              %{settings: %{"mode" => "ok", "test_mode" => "fail"}},
              actor: admin
            )

          assert {:ok, tested} = Backups.test_destination(d.id, actor: admin)
          refute tested.last_test_error =~ @other_secret
          refute inspect(tested) =~ @other_secret

          :ok = Backups.destroy_backup_destination(d, actor: admin)
        end)

      refute log =~ @secret
      refute log =~ @other_secret

      for type <- [
            :backup_destination_created,
            :backup_destination_changed,
            :backup_destination_tested,
            :backup_destination_deleted
          ],
          event <- events(type) do
        refute inspect(event.metadata) =~ @secret
        refute inspect(event.metadata) =~ @other_secret
        # No setting's value either.
        refute inspect(event.metadata) =~ "test_mode"
      end
    end

    test "a blank secret on update keeps the stored one" do
      admin = platform_admin()
      d = destination!(%{}, admin)
      before = stored_ciphertext(d.id)

      # Each save from the row the last one returned: `:update` refuses a
      # stale record (#2952).
      Enum.reduce([%{}, %{"token" => ""}, %{"token" => "   "}, %{"token" => nil}], d, fn blank,
                                                                                         d ->
        assert {:ok, d} =
                 Backups.update_backup_destination(
                   d,
                   %{name: "Renamed #{map_size(blank)}#{inspect(blank)}", secrets: blank},
                   actor: admin
                 )

        assert stored_ciphertext(d.id) == before
        d
      end)

      assert {:ok, %Config{secrets: %{"token" => @secret}}} = resolve(d)
    end

    test "a secret given replaces the stored one, and is recorded as changed without its value" do
      admin = platform_admin()
      d = destination!(%{}, admin)

      {:ok, _} =
        Backups.update_backup_destination(d, %{secrets: %{"token" => @other_secret}},
          actor: admin
        )

      assert {:ok, %Config{secrets: %{"token" => @other_secret}}} = resolve(d)

      assert [%{metadata: %{"changed" => "secrets", "secrets_changed" => true}}] =
               events(:backup_destination_changed)
    end

    test "survive a SECRET_KEY_BASE rotation through mix kiln.vault.reencrypt" do
      use_secret(@old)
      d = destination!()

      use_secret(@new)
      assert resolve(d) == {:error, :undecryptable}

      reports = Reencrypt.run(old_secret_key_bases: [@old])

      assert %{rotated: rotated, unreadable: []} =
               Enum.find(reports, &(&1.table == "backup_destinations"))

      assert rotated >= 1
      assert {:ok, %Config{secrets: %{"token" => @secret}}} = resolve(d)
    end

    test "that no key opens resolve to :undecryptable, and a Test says so" do
      use_secret(@old)
      admin = platform_admin()
      d = destination!(%{}, admin)

      use_secret(@new)
      assert resolve(d) == {:error, :undecryptable}

      assert {:ok, tested} = Backups.test_destination(d.id, actor: admin)
      assert tested.last_test_ok == false
      assert tested.last_test_error =~ "credentials can't be decrypted"

      # Re-entering them is the way out.
      assert {:ok, _} =
               Backups.update_backup_destination(d, %{secrets: %{"token" => @other_secret}},
                 actor: admin
               )

      assert {:ok, %Config{secrets: %{"token" => @other_secret}}} = resolve(d)
    end

    test "a secret field can't be a setting, nor a setting a secret" do
      assert {:error, error} =
               Backups.create_backup_destination(
                 %{name: "x", kind: "fake", settings: %{"mode" => "ok", "token" => @secret}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "token is a secret"
      refute messages(error) =~ @secret

      assert {:error, error} =
               Backups.create_backup_destination(
                 %{
                   name: "x",
                   kind: "fake",
                   settings: %{"mode" => "ok"},
                   secrets: %{"mode" => "x"}
                 },
                 actor: platform_admin()
               )

      assert messages(error) =~ "mode is not a secret"
    end
  end

  describe "what a save refuses" do
    test "an unknown kind" do
      assert {:error, error} =
               Backups.create_backup_destination(%{name: "x", kind: "nope", settings: %{}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "no installed backup destination has this kind"
    end

    test "a smuggled \"remote\" setting, the env destination's alone" do
      for {kind, settings} <- [
            {"rclone", %{"remote_name" => "r2", "remote" => ":s3,secret_access_key=x:bucket"}},
            {"fake", %{"mode" => "ok", "remote" => "anything:"}}
          ] do
        assert {:error, error} =
                 Backups.create_backup_destination(%{name: "x", kind: kind, settings: settings},
                   actor: platform_admin()
                 )

        assert messages(error) =~ "remote is not a setting of this kind"
      end

      assert Backups.list_backup_destinations!(actor: platform_admin()) == []
    end

    test "a missing required field, and a setting of the wrong type" do
      assert {:error, error} =
               Backups.create_backup_destination(%{name: "x", kind: "fake", settings: %{}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "mode is required"

      assert {:error, error} =
               Backups.create_backup_destination(
                 %{name: "x", kind: "fake", settings: %{"mode" => 3}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "mode has the wrong type"
    end

    test "what the adapter's own validate/1 refuses" do
      assert {:error, error} =
               Backups.create_backup_destination(
                 %{name: "x", kind: "fake", settings: %{"mode" => "fail"}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "the store refused"
    end

    test "a ninth enabled destination; a disabled one is fine, until it is enabled" do
      admin = platform_admin()
      for _ <- 1..DestinationConfig.max_enabled(), do: destination!(%{}, admin)

      assert {:error, error} =
               Backups.create_backup_destination(
                 %{name: "Ninth", kind: "fake", settings: %{"mode" => "ok"}},
                 actor: admin
               )

      assert messages(error) =~ "at most 8 destinations can be enabled"

      ninth = destination!(%{enabled: false}, admin)

      assert {:error, error} =
               Backups.update_backup_destination(ninth, %{enabled: true}, actor: admin)

      assert messages(error) =~ "at most 8"

      [first | _] = Backups.list_enabled_backup_destinations!(actor: admin)
      {:ok, _} = Backups.update_backup_destination(first, %{enabled: false}, actor: admin)

      assert {:ok, %{enabled: true}} =
               Backups.update_backup_destination(ninth, %{enabled: true}, actor: admin)
    end

    test "a duplicate name" do
      admin = platform_admin()
      destination!(%{name: "Offsite"}, admin)

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.create_backup_destination(
                 %{name: "Offsite", kind: "fake", settings: %{"mode" => "ok"}},
                 actor: admin
               )
    end
  end

  describe "where a destination writes (critic change 2)" do
    @tag :tmp_dir
    test "can't change after create; other edits still save", %{tmp_dir: tmp} do
      root = local_root(tmp)
      {:ok, d} = local(Path.join(root, "a"))

      assert {:error, error} =
               Backups.update_backup_destination(
                 d,
                 %{settings: %{"path" => Path.join(root, "b")}},
                 actor: platform_admin()
               )

      assert messages(error) =~ "add a new destination instead"

      # The same place, written differently, is not a move.
      assert {:ok, _} =
               Backups.update_backup_destination(
                 d,
                 %{settings: %{"path" => Path.join(root, "a") <> "/"}, name: "Renamed"},
                 actor: platform_admin()
               )
    end

    test "kind can't be changed at all" do
      d = destination!()

      assert {:error, %Ash.Error.Invalid{}} =
               Backups.update_backup_destination(d, %{kind: "local"}, actor: platform_admin())
    end

    @tag :tmp_dir
    test "may not be, contain or sit inside the env remote", %{tmp_dir: tmp} do
      root = local_root(tmp)
      env = Path.join(root, "env")
      File.mkdir_p!(env)
      backups_env(:rclone_remote, env)

      for path <- [env, Path.join(env, "inside"), root] do
        assert {:error, error} = local(path)
        assert messages(error) =~ "another destination", "for #{path}"
      end

      assert {:ok, _} = local(Path.join(root, "envelope"))
    end

    @tag :tmp_dir
    test "may not be, contain or sit inside another destination", %{tmp_dir: tmp} do
      root = local_root(tmp)
      {:ok, _} = local(Path.join(root, "a/b"))

      for path <- [Path.join(root, "a/b"), Path.join(root, "a/b/c"), Path.join(root, "a")] do
        assert {:error, error} = local(path)
        assert messages(error) =~ "another destination", "for #{path}"
      end

      # Whole segments: a/bc is a place of its own.
      assert {:ok, _} = local(Path.join(root, "a/bc"))
    end

    # #3088: only an exact overlap is refused. A bucket of the same name on
    # another host may be another store, so it saves; retention then keeps
    # off both (`Retention.prune_blocker/3`).
    test "an S3 bucket of the same name on another host saves; on the same host it doesn't" do
      s3 = fn endpoint, prefix ->
        Backups.create_backup_destination(
          %{
            name: "Bucket #{System.unique_integer([:positive])}",
            kind: "s3",
            settings: %{
              "endpoint" => endpoint,
              "region" => "us-east-1",
              "bucket" => "kiln",
              "prefix" => prefix
            },
            secrets: %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}
          },
          actor: platform_admin()
        )
      end

      assert {:ok, _} = s3.("https://s3.amazonaws.com", "site")

      assert {:error, error} = s3.("https://s3.amazonaws.com", "site/inner")
      assert messages(error) =~ "another destination"

      assert {:ok, _} = s3.("https://s3.us-east-1.amazonaws.com", "site")
    end

    # #3141: an endpoint that is a bucket's own name writes into that bucket,
    # not the bucket setting's, so where it writes hides from the overlap
    # checks. Refused on create; a row stored before still saves and runs.
    defp s3_settings(endpoint, bucket \\ "site") do
      %{"endpoint" => endpoint, "region" => "us-east-1", "bucket" => bucket}
    end

    @s3_secrets %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}

    test "a new S3 destination whose endpoint names a bucket is refused, naming the fix" do
      create = fn endpoint ->
        Backups.create_backup_destination(
          %{
            name: "Bucket #{System.unique_integer([:positive])}",
            kind: "s3",
            settings: s3_settings(endpoint),
            secrets: @s3_secrets
          },
          actor: platform_admin()
        )
      end

      assert {:error, error} = create.("https://kiln.s3.amazonaws.com")

      assert messages(error) ==
               "the endpoint names a bucket (kiln): use the service endpoint " <>
                 "(https://s3.amazonaws.com) and put the bucket in the bucket field"

      assert {:error, error} = create.("https://kiln.s3.dualstack.us-east-1.amazonaws.com")
      assert messages(error) =~ "(https://s3.dualstack.us-east-1.amazonaws.com)"

      # path_style changes nothing: the host still names the bucket.
      assert {:error, _} =
               Backups.create_backup_destination(
                 %{
                   name: "Path style",
                   kind: "s3",
                   settings:
                     Map.put(s3_settings("https://kiln.s3.wasabisys.com"), "path_style", true),
                   secrets: @s3_secrets
                 },
                 actor: platform_admin()
               )

      # The service endpoint, and hosts of no known store, save.
      assert {:ok, _} = create.("https://s3.amazonaws.com")
      assert {:ok, _} = create.("https://backup.s3.corp.example")
    end

    test "an S3 destination stored with such an endpoint still saves new secrets and settings" do
      admin = platform_admin()

      stored =
        Ash.Seed.seed!(DestinationConfig, %{
          name: "Stored before #3141",
          kind: "s3",
          settings: s3_settings("https://kiln.s3.amazonaws.com"),
          secrets_encrypted: DestinationConfig.encrypt_secrets(@s3_secrets)
        })

      assert {:ok, rotated} =
               Backups.update_backup_destination(
                 stored,
                 %{secrets: %{"secret_access_key" => "rotated-secret-test"}},
                 actor: admin
               )

      assert {:ok, _} =
               Backups.update_backup_destination(
                 rotated,
                 %{settings: Map.put(rotated.settings, "path_style", true)},
                 actor: admin
               )
    end

    test "a new destination overlapping a stored one through the bucket in its host is refused" do
      Ash.Seed.seed!(DestinationConfig, %{
        name: "Stored before #3141",
        kind: "s3",
        settings: s3_settings("https://kiln.s3.amazonaws.com"),
        secrets_encrypted: DestinationConfig.encrypt_secrets(@s3_secrets)
      })

      assert {:error, error} =
               Backups.create_backup_destination(
                 %{
                   name: "The same place",
                   kind: "s3",
                   settings:
                     Map.put(s3_settings("https://s3.amazonaws.com", "kiln"), "prefix", "site/a"),
                   secrets: @s3_secrets
                 },
                 actor: platform_admin()
               )

      assert messages(error) =~ "another destination"

      assert {:ok, _} =
               Backups.create_backup_destination(
                 %{
                   name: "Beside it",
                   kind: "s3",
                   settings:
                     Map.put(s3_settings("https://s3.amazonaws.com", "kiln"), "prefix", "other"),
                   secrets: @s3_secrets
                 },
                 actor: platform_admin()
               )
    end
  end

  # #2222: a WebDAV server, checked on save without being contacted (the
  # test env resolves no names, so nothing is pinned).
  describe "a WebDAV destination" do
    alias KilnCMS.Backups.Destination.Webdav

    @webdav_password "webdav-app-password-123"

    defp webdav(url, attrs \\ %{}) do
      Backups.create_backup_destination(
        Map.merge(
          %{
            name: "Cloud #{System.unique_integer([:positive])}",
            kind: "webdav",
            settings: %{"url" => url, "username" => "alice"},
            secrets: %{"password" => @webdav_password}
          },
          attrs
        ),
        actor: platform_admin()
      )
    end

    test "saves with its password encrypted, and resolves to the adapter's config" do
      assert {:ok, d} = webdav("https://cloud.example.com/remote.php/dav/files/alice/Backups")

      refute stored_ciphertext(d.id) =~ @webdav_password
      refute inspect(d) =~ @webdav_password

      assert {:ok, %Config{kind: "webdav", secrets: %{"password" => @webdav_password}}} =
               resolve(d)
    end

    test "http://, a URL with a password in it, or no password is refused" do
      assert {:error, error} = webdav("http://cloud.example.com/dav")
      assert messages(error) =~ "the URL must use https://"

      assert {:error, error} = webdav("https://alice:pw@cloud.example.com/dav")
      assert messages(error) =~ "must not hold a username or password"

      assert {:error, error} = webdav("https://cloud.example.com/dav", %{secrets: %{}})
      assert messages(error) =~ "password"
    end

    test "a private host is refused until BACKUP_WEBDAV_PRIVATE_HOSTS lists it" do
      assert {:error, error} = webdav("https://10.0.0.5/dav")
      assert messages(error) =~ "BACKUP_WEBDAV_PRIVATE_HOSTS"

      previous = Application.get_env(:kiln_cms, Webdav, [])
      Application.put_env(:kiln_cms, Webdav, Keyword.put(previous, :private_hosts, ["10.0.0.5"]))
      on_exit(fn -> Application.put_env(:kiln_cms, Webdav, previous) end)

      assert {:ok, _} = webdav("https://10.0.0.5/dav")
    end

    test "the URL and username can't change after create; the password can" do
      {:ok, d} = webdav("https://cloud.example.com/dav/kiln")

      for settings <- [
            %{"url" => "https://cloud.example.com/dav/other", "username" => "alice"},
            %{"url" => "https://cloud.example.com/dav/kiln", "username" => "bob"}
          ] do
        assert {:error, error} =
                 Backups.update_backup_destination(d, %{settings: settings},
                   actor: platform_admin()
                 )

        assert messages(error) =~ "add a new destination instead"
      end

      # The same place, spelled differently, is not a move.
      assert {:ok, d} =
               Backups.update_backup_destination(
                 d,
                 %{
                   settings: %{
                     "url" => "https://Cloud.Example.com/dav/kiln/",
                     "username" => "alice"
                   },
                   secrets: %{"password" => @other_secret}
                 },
                 actor: platform_admin()
               )

      assert {:ok, %Config{secrets: %{"password" => @other_secret}}} = resolve(d)
    end

    test "a folder inside another's on the same server and account is refused" do
      assert {:ok, _} = webdav("https://cloud.example.com/dav/kiln")

      assert {:error, error} = webdav("https://cloud.example.com/dav/kiln/inner")
      assert messages(error) =~ "another destination"

      # Nextcloud's legacy URL for the same folder is the same place.
      assert {:ok, _} = webdav("https://cloud.example.com/remote.php/dav/files/alice/Backups")

      assert {:error, error} = webdav("https://cloud.example.com/remote.php/webdav/Backups")
      assert messages(error) =~ "another destination"

      # Another account, or another host, may be another place: it saves,
      # and retention keeps off both.
      assert {:ok, _} =
               webdav("https://cloud.example.com/dav/kiln", %{
                 settings: %{"url" => "https://cloud.example.com/dav/kiln", "username" => "bob"}
               })

      assert {:ok, _} = webdav("https://other.example.com/dav/kiln")
    end
  end

  describe "an uninstalled adapter's destination" do
    setup do
      d =
        Ash.Seed.seed!(DestinationConfig, %{
          name: "Removed plugin",
          kind: "gone_plugin",
          settings: %{"bucket" => "b"}
        })

      %{d: d}
    end

    test "still reads, and can be renamed, disabled and deleted", %{d: d} do
      admin = platform_admin()
      assert [%{kind: "gone_plugin"}] = Backups.list_backup_destinations!(actor: admin)

      assert {:ok, d} =
               Backups.update_backup_destination(d, %{name: "Old", enabled: false}, actor: admin)

      # Enabling it again needs the adapter.
      assert {:error, error} =
               Backups.update_backup_destination(d, %{enabled: true}, actor: admin)

      assert messages(error) =~ "no installed backup destination"

      assert :ok = Backups.destroy_backup_destination(d, actor: admin)
    end

    test "is still a destination a backup tries, and fails as not installed", %{d: d} do
      assert {:ok, entries} = Destination.active()
      entry = Enum.find(entries, &(&1["id"] == d.id))
      assert entry["source"] == "db"
      assert Destination.resolve(entry) == {:error, :not_installed}
    end
  end

  describe "Destination.active/0 and resolve/1 with stored destinations" do
    test "lists the env destination first, then the enabled rows by position" do
      backups_env(:rclone_remote, "r2:kiln")
      admin = platform_admin()
      second = destination!(%{name: "Second", position: 2}, admin)
      first = destination!(%{name: "First", position: 1}, admin)
      _off = destination!(%{name: "Off", enabled: false}, admin)

      assert {:ok, [env, a, b]} = Destination.active()
      assert env["source"] == "env"

      assert a == %{
               "key" => "dest:" <> first.id,
               "id" => first.id,
               "kind" => "fake",
               "source" => "db",
               "label" => "First"
             }

      assert b["id"] == second.id
      refute inspect([env, a, b]) =~ @secret
    end

    test "fails closed when the destinations can't be read" do
      destination!()

      log =
        capture_log(fn ->
          assert Backups.with_actor(KilnCMS.SystemActor.new(:firing), &Destination.active/0) ==
                   {:error, :unreadable}
        end)

      assert log =~ "couldn't read the backup destinations"
    end

    test "a destination deleted or disabled since the backup started is :removed" do
      admin = platform_admin()
      d = destination!(%{}, admin)
      {:ok, [entry]} = Destination.active()

      {:ok, _} = Backups.update_backup_destination(d, %{enabled: false}, actor: admin)
      assert Destination.resolve(entry) == {:error, :removed}

      :ok =
        Backups.destroy_backup_destination(Backups.get_backup_destination!(d.id, actor: admin),
          actor: admin
        )

      assert Destination.resolve(entry) == {:error, :removed}
    end
  end

  describe "test_destination/2" do
    test "records the outcome, the node, and an audit event with the admin as actor" do
      admin = platform_admin()
      d = destination!(%{}, admin)

      assert {:ok, tested} = Backups.test_destination(d.id, actor: admin)
      assert tested.last_test_ok == true
      assert tested.last_test_error == nil
      assert tested.last_test_node == to_string(node())
      assert %DateTime{} = tested.last_tested_at

      assert [event] = events(:backup_destination_tested)
      assert event.actor_id == admin.id
      assert event.target_id == d.id

      assert event.metadata == %{
               "name" => d.name,
               "kind" => "fake",
               "ok" => true,
               "node" => to_string(node())
             }
    end

    test "a failing destination records a redacted error" do
      admin = platform_admin()
      d = destination!(%{settings: %{"mode" => "ok", "test_mode" => "fail"}}, admin)

      assert {:ok, tested} = Backups.test_destination(d.id, actor: admin)
      assert tested.last_test_ok == false
      assert tested.last_test_error =~ "the store refused ***"
      refute tested.last_test_error =~ @secret
    end

    test "a hanging destination fails at the bound" do
      admin = platform_admin()
      d = destination!(%{settings: %{"mode" => "ok", "test_mode" => "sleep"}}, admin)

      assert {:ok, tested} = Backups.test_destination(d.id, actor: admin, timeout: 50)
      assert tested.last_test_ok == false
      assert tested.last_test_error =~ "timed out"
    end

    test "an unknown id is :not_found" do
      assert Backups.test_destination(Ash.UUID.generate(), actor: platform_admin()) ==
               {:error, :not_found}
    end

    test "is dated when it began, not when it was recorded (#3427)" do
      admin = platform_admin()

      d =
        destination!(
          %{settings: %{"mode" => "ok", "test_mode" => "sleep", "sleep_ms" => 300}},
          admin
        )

      before = DateTime.utc_now()
      assert {:ok, tested} = Backups.test_destination(d.id, actor: admin)
      assert tested.last_test_ok == true

      assert DateTime.compare(tested.last_tested_at, before) in [:gt, :eq]
      assert DateTime.diff(DateTime.utc_now(), tested.last_tested_at, :millisecond) >= 300

      # No host key on a Fake: no fingerprint.
      assert tested.last_test_fingerprint == nil
    end
  end

  # #3427: a passing SFTP Test names the key it verified.
  describe "test_destination/2 on an SFTP server" do
    alias KilnCMS.Backups.Destination.Sftp
    alias KilnCMS.Test.SftpServer

    @other "SHA256:" <> String.duplicate("D", 43)

    setup do
      previous = Application.get_env(:kiln_cms, Sftp, [])
      Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
      server = SftpServer.start!(write_delay_ms: 400)

      on_exit(fn ->
        Application.put_env(:kiln_cms, Sftp, previous)

        try do
          SftpServer.stop(server)
        catch
          :exit, _already_stopped -> :ok
        end
      end)

      %{server: server}
    end

    defp sftp!(server) do
      admin = platform_admin()

      row =
        Backups.create_backup_destination!(
          %{
            name: "NAS #{System.unique_integer([:positive])}",
            kind: "sftp",
            enabled: false,
            settings: %{
              "host" => "127.0.0.1",
              "port" => server.port,
              "username" => SftpServer.user(),
              "path" => "/backups"
            },
            secrets: %{"password" => SftpServer.password()}
          },
          actor: admin
        )

      trust!(row, server.fingerprint, nil)
    end

    defp trust!(row, fingerprint, previous) do
      {:ok, row} =
        Backups.trust_backup_destination_host_key(
          row,
          row.host_key["algorithm"] || "ssh-ed25519",
          fingerprint,
          :entered,
          %{previous_fingerprint: previous, scanned_for: Sftp.Target.server(row.settings)},
          actor: platform_admin()
        )

      row
    end

    test "a passing Test records the trusted key's fingerprint", %{server: server} do
      row = sftp!(server)

      assert {:ok, %{last_test_ok: true} = tested} =
               Backups.test_destination(row.id, actor: platform_admin())

      assert tested.last_test_fingerprint == server.fingerprint

      # The security log names it too (#3768).
      assert [%{metadata: metadata}] = events(:backup_destination_tested)
      assert metadata["ok"] == true
      assert metadata["fingerprint"] == server.fingerprint
    end

    test "a failed Test records none", %{server: server} do
      row = sftp!(server)

      assert {:ok, %{last_test_ok: true}} =
               Backups.test_destination(row.id, actor: platform_admin())

      SftpServer.stop(server)

      assert {:ok, %{last_test_ok: false} = tested} =
               Backups.test_destination(row.id, actor: platform_admin())

      assert tested.last_test_fingerprint == nil

      assert [failed] =
               Enum.filter(events(:backup_destination_tested), &(&1.metadata["ok"] == false))

      refute Map.has_key?(failed.metadata, "fingerprint")
    end

    test "a Test in flight across a re-trust records the key it ran under, and proves nothing",
         %{server: server} do
      row = sftp!(server)
      admin = platform_admin()

      task = Task.async(fn -> Backups.test_destination(row.id, actor: admin) end)

      # Logged in, writing its probe (held 400 ms): another key is trusted.
      assert_receive {:sftp_auth, :password, _user}, 5_000
      retrusted = trust!(row, @other, server.fingerprint)

      assert {:ok, %{last_test_ok: true} = returned} = Task.await(task, 10_000)

      # What the Test answers is the row as it is now, with its own outcome
      # (#3768): the key trusted meanwhile, not the one it began with.
      assert returned.host_key["fingerprint"] == @other
      assert returned.last_test_fingerprint == server.fingerprint

      tested = Backups.get_backup_destination!(row.id, actor: admin)
      assert tested.last_test_fingerprint == server.fingerprint
      assert tested.host_key["fingerprint"] == @other

      {:ok, trusted_at, _offset} = DateTime.from_iso8601(retrusted.host_key["trusted_at"])
      assert DateTime.compare(tested.last_tested_at, trusted_at) == :lt

      # Beside a row on another server tested well after both trusts, the
      # pair stays blocked: this row's Test never saw the key it trusts now.
      partner = %{
        id: Ash.UUID.generate(),
        kind: "sftp",
        settings: %{row.settings | "host" => "nas-b.test"},
        host_key: %{
          "algorithm" => tested.host_key["algorithm"],
          "fingerprint" => "SHA256:" <> String.duplicate("B", 43),
          "trusted_at" => DateTime.to_iso8601(DateTime.add(trusted_at, -3600))
        },
        last_test_ok: true,
        last_tested_at: DateTime.add(DateTime.utc_now(), 3600),
        last_test_fingerprint: "SHA256:" <> String.duplicate("B", 43),
        host_key_refused_at: nil
      }

      {:ok, config} = DestinationConfig.to_config(tested)

      assert KilnCMS.Backups.Retention.prune_blocker(config, [tested, partner], nil) ==
               :destination_overlap_possible_sftp
    end
  end

  describe "the audit log" do
    test "records create, change and delete with names, never settings values" do
      admin = platform_admin()
      d = destination!(%{name: "Nas"}, admin)

      assert [%{metadata: created}] = events(:backup_destination_created)

      assert created == %{
               "name" => "Nas",
               "kind" => "fake",
               "enabled" => true,
               "prune" => true,
               "secrets_changed" => true
             }

      {:ok, d} = Backups.update_backup_destination(d, %{prune: false, position: 3}, actor: admin)

      assert [%{metadata: %{"changed" => "position,prune", "prune" => false}}] =
               events(:backup_destination_changed)

      # Nothing changed: no event.
      {:ok, d} = Backups.update_backup_destination(d, %{prune: false}, actor: admin)
      assert length(events(:backup_destination_changed)) == 1

      :ok = Backups.destroy_backup_destination(d, actor: admin)

      assert [%{metadata: %{"name" => "Nas", "kind" => "fake", "enabled" => true}}] =
               events(:backup_destination_deleted)
    end
  end

  describe "discovery" do
    test "the vault walk finds the column" do
      assert {DestinationConfig, :secrets_encrypted} in Vault.encrypted_attributes()
    end
  end

  # #2952: a save from a stale record is refused; a Test is not an edit.
  describe "a stale save" do
    test "is refused, and the other save stands" do
      admin = platform_admin()
      opened = destination!(%{name: "Offsite"}, admin)

      {:ok, _} = Backups.update_backup_destination(opened, %{prune: false}, actor: admin)

      assert {:error, %Ash.Error.Invalid{errors: errors}} =
               Backups.update_backup_destination(opened, %{name: "Renamed"}, actor: admin)

      assert Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

      assert %{name: "Offsite", prune: false} =
               Backups.get_backup_destination!(opened.id, actor: admin)

      assert [%{metadata: %{"changed" => "prune"}}] = events(:backup_destination_changed)
    end

    test "a Test leaves updated_at, so a record read before it still saves" do
      admin = platform_admin()
      opened = destination!(%{}, admin)

      assert {:ok, tested} = Backups.test_destination(opened.id, actor: admin)
      assert tested.updated_at == opened.updated_at
      assert %DateTime{} = tested.last_tested_at

      assert {:ok, %{name: "After the test"}} =
               Backups.update_backup_destination(opened, %{name: "After the test"}, actor: admin)
    end
  end

  # The cap under concurrency (#2952) is `DestinationCapRaceTest`: it needs
  # two real connections, which the sandbox doesn't give.

  # #2952: the env destination's Test, behind its read-only row's button.
  describe "test_env_destination/1" do
    @tag :tmp_dir
    test "runs the Rclone check on BACKUP_RCLONE_REMOTE and records nothing", %{tmp_dir: tmp} do
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      store = fake_rclone!(tmp)
      backups_env(:rclone_remote, "offsite:kiln/backups")

      assert {:ok, %{ok: true, error: nil, label: "offsite:kiln/backups"} = result} =
               Backups.test_env_destination(actor: platform_admin())

      assert result.node == to_string(node())
      assert %DateTime{} = result.at
      # The probe was written, read back and removed.
      assert File.ls!(store) == []
      assert events(:backup_destination_tested) == []
    end

    @tag :tmp_dir
    test "a failure is scrubbed of a connection-string remote's credentials", %{tmp_dir: tmp} do
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      fake_rclone!(tmp, fail?: true)

      backups_env(
        :rclone_remote,
        ":s3,access_key_id=AKIAENVTEST,secret_access_key=hunter2envtest:bucket"
      )

      assert {:ok, %{ok: false, error: error, label: label}} =
               Backups.test_env_destination(actor: platform_admin())

      assert error =~ "copyto refused"

      for secret <- ["AKIAENVTEST", "hunter2envtest"] do
        refute error =~ secret
        refute label =~ secret
      end
    end

    test "anyone but a platform admin is refused before anything runs" do
      backups_env(:rclone_remote, "offsite:kiln/backups")

      for actor <- [user(:editor), user(:viewer), site_admin(), nil] do
        assert {:error, %Ash.Error.Forbidden{}} = Backups.test_env_destination(actor: actor)
      end
    end

    test "with BACKUP_RCLONE_REMOTE unset it is :not_set" do
      backups_env(:rclone_remote, nil)
      assert Backups.test_env_destination(actor: platform_admin()) == {:error, :not_set}
    end
  end
end
