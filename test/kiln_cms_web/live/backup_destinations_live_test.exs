defmodule KilnCMSWeb.BackupDestinationsLiveTest do
  @moduledoc """
  The Destinations tab (`/editor/backups/destinations`, #2220): who may use
  it, the forms generated from an adapter's fields, that a secret never
  reaches the page, Test, reorder, enable and delete, and that every write
  is audited.

  `async: false`: the backup config (directory, the Local roots,
  `BACKUP_RCLONE_REMOTE`) is VM-wide `Application` env.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log
  @moduletag :tmp_dir

  import KilnCMS.Test.BackupSchedules, only: [user: 1, site_admin: 0, platform_admin: 0]
  import KilnCMS.Test.BackupDestinations, only: [destination!: 3, fake_rclone!: 2]
  import Phoenix.LiveViewTest

  alias KilnCMS.Backups
  alias KilnCMS.Test.LocatedDestinations
  alias KilnCMS.Test.LocatedDestinations.{Located, LocatedOther}
  alias KilnCMSWeb.BackupDestinationsLive

  @path "/editor/backups/destinations"
  @secret "s3cr3t-dest-token-9f2c"

  setup %{tmp_dir: tmp} do
    original = Application.get_env(:kiln_cms, KilnCMS.Backups, [])
    on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Backups, original) end)

    root = Path.join(tmp, "root")
    File.mkdir_p!(root)

    put_backups(
      enabled: true,
      dir: Path.join(tmp, "backups"),
      media_dir: nil,
      rclone_remote: nil,
      local_destination_roots: []
    )

    %{root: root}
  end

  defp put_backups(opts) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Backups,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Backups, []), opts)
    )
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(signed_in(user))
  end

  # Signed in through the password strategy, as `BackupScheduleLiveTest`
  # does, so the session carries a real token.
  defp signed_in(user) do
    strategy = AshAuthentication.Info.strategy!(KilnCMS.Accounts.User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    user
  end

  defp mount(conn, user \\ platform_admin(), locale \\ nil) do
    conn = log_in(conn, user)
    conn = if locale, do: Plug.Conn.put_session(conn, "locale", locale), else: conn
    {:ok, lv, _html} = live(conn, @path)
    lv
  end

  defp stored(id), do: Backups.get_backup_destination!(id, actor: Backups.system())

  defp all_destinations,
    do: Backups.list_backup_destinations!(actor: Backups.system()) |> Enum.sort_by(& &1.position)

  defp events(type) do
    KilnCMS.Security.list_instance_events!(actor: platform_admin(), page: [limit: 100])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  # A Fake destination with the secret `@secret`.
  defp fake!(attrs \\ %{}), do: destination!(attrs, platform_admin(), @secret)

  describe "who can use it" do
    test "anonymous is sent to sign in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, @path)
    end

    test "an editor and a viewer are turned away", %{conn: conn} do
      for role <- [:editor, :viewer] do
        assert {:error, {:redirect, _}} = conn |> log_in(user(role)) |> live(@path)
      end
    end

    # The route's gate is a per-org admin tier; a destination receives the
    # whole instance's backups.
    test "an org admin who is not a platform admin is turned away by the page itself",
         %{conn: conn} do
      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               conn |> log_in(site_admin()) |> live(@path)
    end

    test "a platform admin gets the tab, marked current", %{conn: conn} do
      lv = mount(conn)

      assert has_element?(lv, "#backup-tab-destinations[aria-current=page]", "Destinations")
      assert has_element?(lv, "#backup-tab-history[href='/editor/backups']")
      assert has_element?(lv, "#backup-tab-schedule[href='/editor/backups/schedules']")
      assert has_element?(lv, "#backup-destinations-empty")
    end
  end

  # Called directly: a refused mount leaves no socket to push events down, so
  # the question is what each handler does on its own with a socket whose
  # user is not (or no longer) a platform admin. Nothing is written, tested
  # or read first.
  describe "each handler refuses a socket that isn't a platform admin's" do
    setup do
      row = fake!()

      expired = %{
        role: :editor,
        granted_role: :admin,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      sockets =
        for user <- [%{role: :editor}, expired, site_admin()] do
          %Phoenix.LiveView.Socket{
            assigns: %{
              __changed__: %{},
              flash: %{},
              current_user: user,
              testing: MapSet.new(),
              picking?: true,
              editing: :new,
              kind: "fake",
              fields: [],
              destinations: [row]
            }
          }
        end

      %{row: row, sockets: sockets}
    end

    defp assert_denied({:noreply, socket}) do
      assert {:live, :redirect, %{to: "/access-denied?needs=platform"}} = socket.redirected
      assert socket.assigns.flash == %{}
    end

    test "every event is refused, and nothing changes", %{row: row, sockets: sockets} do
      params = %{
        "id" => row.id,
        "kind" => "fake",
        "dir" => "down",
        "destination" => %{
          "name" => "Forged",
          "enabled" => "false",
          "settings" => %{"mode" => "ok"},
          "secrets" => %{"token" => "forged"}
        }
      }

      for socket <- sockets,
          event <- ~w(new pick edit cancel validate save toggle delete move test test_env) do
        assert_denied(BackupDestinationsLive.handle_event(event, params, socket))
      end

      adopt = %{"destination" => row.id, "dir" => Ecto.UUID.generate(), "adopt" => "true"}

      for socket <- sockets do
        assert_denied(BackupDestinationsLive.handle_event("adopt", adopt, socket))
      end

      assert stored(row.id).adoptions == []
      assert events(:backup_destination_adoptions_changed) == []

      assert [%{id: id, name: name, enabled: true}] = all_destinations()
      assert id == row.id
      assert name == row.name
      assert events(:backup_destination_tested) == []
    end

    test "a Test's result is not applied for someone no longer a platform admin", %{
      row: row,
      sockets: sockets
    } do
      for socket <- sockets do
        assert_denied(
          BackupDestinationsLive.handle_async({:test, row.id}, {:ok, {:ok, row}}, socket)
        )

        assert_denied(
          BackupDestinationsLive.handle_async({:test, row.id}, {:exit, :boom}, socket)
        )

        # Nor which other backup directories sent backups there.
        assert_denied(
          BackupDestinationsLive.handle_async(:other_dirs, {:ok, %{row.id => {:ok, []}}}, socket)
        )
      end
    end

    test "handle_params sends them away", %{sockets: sockets} do
      for socket <- sockets do
        assert_denied(BackupDestinationsLive.handle_params(%{}, @path, socket))
      end
    end

    test "a connected page whose admin lost the role is sent away on the next click", %{
      conn: conn,
      row: row
    } do
      admin = platform_admin()

      for event <- ~w(toggle test test_env edit delete move) do
        lv = mount(conn, admin)

        :sys.replace_state(lv.pid, fn state ->
          update_in(
            state.socket,
            &Phoenix.Component.assign(&1, :current_user, %{admin | role: :editor})
          )
        end)

        assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
                 render_click(lv, event, %{"id" => row.id, "dir" => "down"})
      end

      assert stored(row.id).enabled
      assert is_nil(stored(row.id).last_tested_at)
    end

    test "a pending list of other backup directories is not applied after a demotion", %{
      conn: conn
    } do
      admin = platform_admin()
      test = self()

      # The read of the running servers, in the page's task, waits until
      # the admin has been demoted.
      put_backups(
        live_beats_reader: fn _within_s ->
          send(test, {:reading, self()})

          receive do
            :go -> {:ok, []}
          end
        end
      )

      lv = mount(conn, admin)
      assert_receive {:reading, task}

      :sys.replace_state(lv.pid, fn state ->
        update_in(
          state.socket,
          &Phoenix.Component.assign(&1, :current_user, %{admin | role: :editor})
        )
      end)

      send(task, :go)
      assert_redirect(lv, "/access-denied?needs=platform")
    end

    test "a page whose admin lost the role can't adopt a backup directory", %{
      conn: conn,
      row: row
    } do
      admin = platform_admin()
      lv = mount(conn, admin)

      :sys.replace_state(lv.pid, fn state ->
        update_in(
          state.socket,
          &Phoenix.Component.assign(&1, :current_user, %{admin | role: :editor})
        )
      end)

      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               render_click(lv, "adopt", %{
                 "destination" => row.id,
                 "dir" => Ecto.UUID.generate(),
                 "adopt" => "true"
               })

      assert stored(row.id).adoptions == []
    end
  end

  describe "adding a destination" do
    test "picks a kind, generates the form from its fields, saves it and audits it", %{
      conn: conn
    } do
      lv = mount(conn)

      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-fake") |> render_click()

      # The adapter's fields, humanized; the secret a password box with no value.
      assert has_element?(lv, "#destination-new-mode[name='destination[settings][mode]']")
      assert has_element?(lv, "label[for=destination-new-test_mode]", "Test mode")

      assert has_element?(
               lv,
               "input#destination-new-token[type=password][name='destination[secrets][token]'][value='']"
             )

      html =
        lv
        |> form("#destination-form",
          destination: %{
            name: "Offsite NAS",
            settings: %{mode: "ok"},
            secrets: %{token: @secret}
          }
        )
        |> render_submit()

      refute html =~ @secret
      assert html =~ "Destination added."

      assert [
               %{name: "Offsite NAS", kind: "fake", enabled: true, settings: %{"mode" => "ok"}} =
                 row
             ] =
               all_destinations()

      assert {:ok, %{"token" => @secret}} =
               KilnCMS.Backups.DestinationConfig.decrypt_secrets(row.secrets_encrypted)

      assert [%{target_id: target}] = events(:backup_destination_created)
      assert target == row.id
      assert has_element?(lv, "#backup-destination-#{row.id}", "Offsite NAS")
    end

    test "a refused save shows the error under the field and never the secret", %{conn: conn} do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-fake") |> render_click()

      # `mode` is required.
      html =
        lv
        |> form("#destination-form",
          destination: %{name: "No mode", secrets: %{token: @secret}}
        )
        |> render_submit()

      refute html =~ @secret
      assert has_element?(lv, "#destination-form", "mode is required")
      assert all_destinations() == []

      # The adapter's own `validate/1` refuses, naming the secret: scrubbed.
      html =
        lv
        |> form("#destination-form",
          destination: %{name: "Failing", settings: %{mode: "fail"}, secrets: %{token: @secret}}
        )
        |> render_submit()

      refute html =~ @secret
      assert has_element?(lv, "#destination-form-errors", "the store refused")
      assert all_destinations() == []
    end

    test "a submitted kind is never read: the picked one is saved", %{conn: conn} do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-fake") |> render_click()

      render_submit(lv, "save", %{
        "destination" => %{"name" => "Picked", "kind" => "local", "settings" => %{"mode" => "ok"}}
      })

      assert [%{kind: "fake"}] = all_destinations()
    end

    test "Local is offered only when BACKUP_LOCAL_DESTINATION_ROOTS lists somewhere", %{
      conn: conn,
      root: root
    } do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()

      refute has_element?(lv, "#destination-kind-local")
      assert has_element?(lv, "#destination-local-hint", "BACKUP_LOCAL_DESTINATION_ROOTS")
      assert has_element?(lv, "#destination-kind-rclone")

      # A forged pick of it is ignored.
      render_click(lv, "pick", %{"kind" => "local"})
      refute has_element?(lv, "#destination-form")

      put_backups(local_destination_roots: [root])
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()

      assert has_element?(lv, "#destination-kind-local", "Directory on this server")
      refute has_element?(lv, "#destination-local-hint")
    end
  end

  describe "an S3 destination (#2221)" do
    @key_id "AKIDS3FORMTEST"
    @s3_secret "s3-form-secret-access-key"

    test "both keys are write-only, the lifecycle hint is shown, and the row says where", %{
      conn: conn
    } do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-s3") |> render_click()

      for name <- ["access_key_id", "secret_access_key"] do
        assert has_element?(
                 lv,
                 "input#destination-new-#{name}[type=password][name='destination[secrets][#{name}]'][value='']"
               )
      end

      assert has_element?(lv, "#destination-s3-hint", "lifecycle rule")

      # #3084: S3 uploads resume, said once; the lifecycle rule stays in its
      # own hint.
      assert has_element?(lv, "#destination-resume-hint", "Uploads resume after an interruption.")

      # #3087: "Access key ID", not humanize's "Access key"; Path style says
      # when a private host needs it.
      assert has_element?(lv, "label[for=destination-new-access_key_id]", "Access key ID")
      assert has_element?(lv, "label[for=destination-new-secret_access_key]", "Secret access key")

      assert has_element?(
               lv,
               "#destination-new-path_style-hint",
               "Required for a private host unless <bucket>.<host> is listed in BACKUP_S3_PRIVATE_HOSTS."
             )

      assert has_element?(
               lv,
               ~s(#destination-new-path_style[aria-describedby="destination-new-path_style-hint"])
             )

      html =
        lv
        |> form("#destination-form",
          destination: %{
            name: "Bucket",
            settings: %{
              endpoint: "https://s3.test",
              region: "auto",
              bucket: "kiln-backups",
              prefix: "/site/",
              path_style: "true"
            },
            secrets: %{access_key_id: @key_id, secret_access_key: @s3_secret}
          }
        )
        |> render_submit()

      assert html =~ "Destination added."
      refute html =~ @key_id
      refute html =~ @s3_secret

      assert [%{kind: "s3", settings: %{"path_style" => true}} = row] = all_destinations()
      refute Map.has_key?(row.settings, "access_key_id")

      assert {:ok, %{"access_key_id" => @key_id, "secret_access_key" => @s3_secret}} =
               KilnCMS.Backups.DestinationConfig.decrypt_secrets(row.secrets_encrypted)

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=location]",
               "s3://kiln-backups/site (s3.test)"
             )

      # Editing: where it writes is fixed, and neither key comes back.
      html = lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()
      refute html =~ @key_id
      refute html =~ @s3_secret

      for name <- ["endpoint", "bucket", "prefix"] do
        assert has_element?(lv, "input#destination-#{row.id}-#{name}[readonly][data-locked=true]")
      end

      refute has_element?(lv, "input#destination-#{row.id}-region[readonly]")
    end

    test "an endpoint over http:// is refused unless its host is listed", %{conn: conn} do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-s3") |> render_click()

      lv
      |> form("#destination-form",
        destination: %{
          name: "LAN",
          settings: %{endpoint: "http://minio.lan:9000", region: "us-east-1", bucket: "kiln"},
          secrets: %{access_key_id: @key_id, secret_access_key: @s3_secret}
        }
      )
      |> render_submit()

      assert has_element?(lv, "#destination-form-panel", "BACKUP_S3_PRIVATE_HOSTS")
      assert all_destinations() == []
    end

    test "an endpoint that names a bucket is refused with the service endpoint to use (#3141)",
         %{conn: conn} do
      lv = mount(conn)
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-s3") |> render_click()

      lv
      |> form("#destination-form",
        destination: %{
          name: "Bucket URL",
          settings: %{
            endpoint: "https://kiln.s3.us-west-004.backblazeb2.com",
            region: "us-west-004",
            bucket: "site"
          },
          secrets: %{access_key_id: @key_id, secret_access_key: @s3_secret}
        }
      )
      |> render_submit()

      assert has_element?(
               lv,
               "#destination-form-panel",
               "the endpoint names a bucket (kiln): use the service endpoint " <>
                 "(https://s3.us-west-004.backblazeb2.com)"
             )

      assert all_destinations() == []
    end
  end

  describe "editing" do
    test "an S3 destination stored with a bucket in its endpoint says how to move it (#3619)",
         %{conn: conn} do
      s3 = fn endpoint ->
        fake!(%{
          kind: "s3",
          settings: %{
            "endpoint" => endpoint,
            "region" => "us-east-1",
            "bucket" => "site",
            "prefix" => "a"
          },
          secrets: %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}
        })
      end

      service = s3.("https://s3.amazonaws.com")
      legacy = s3.("https://s3.us-east-1.amazonaws.com")

      # A new destination can no longer name a bucket in its endpoint (#3141):
      # store one as a release before it did.
      KilnCMS.Repo.query!(
        "UPDATE backup_destinations SET settings = jsonb_set(settings, '{endpoint}', $1) " <>
          "WHERE id = $2",
        ["https://kiln.s3.amazonaws.com", Ecto.UUID.dump!(legacy.id)]
      )

      lv = mount(conn)
      lv |> element("#backup-destination-#{legacy.id} [data-role=edit]") |> render_click()

      assert has_element?(
               lv,
               "#destination-#{legacy.id}-endpoint-bucket-hint",
               "This endpoint names a bucket. To move it to the service endpoint, " <>
                 "delete this destination, then add it again with the bucket in Bucket."
             )

      assert lv
             |> element("#destination-#{legacy.id}-endpoint-bucket-docs")
             |> render() =~
               "backups.md#move-a-destination-off-an-endpoint-that-names-its-bucket"

      # A destination at the service endpoint shows no such line.
      lv = mount(conn)
      lv |> element("#backup-destination-#{service.id} [data-role=edit]") |> render_click()
      assert has_element?(lv, "#destination-#{service.id}-endpoint")
      refute has_element?(lv, "[data-role=bucket-in-endpoint]")
    end

    test "the secret is never filled in; blank keeps it; the change is audited", %{conn: conn} do
      row = fake!()
      lv = mount(conn)

      html = lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()

      refute html =~ @secret
      assert has_element?(lv, "input#destination-#{row.id}-token[type=password][value='']")
      assert has_element?(lv, "#destination-form", "Leave blank to keep the stored value.")

      html =
        lv
        |> form("#destination-form",
          destination: %{name: "Renamed", secrets: %{token: ""}}
        )
        |> render_submit()

      refute html =~ @secret
      assert html =~ "Destination saved."

      assert %{name: "Renamed"} = updated = stored(row.id)

      assert {:ok, %{"token" => @secret}} =
               KilnCMS.Backups.DestinationConfig.decrypt_secrets(updated.secrets_encrypted)

      assert [%{metadata: %{"changed" => "name"}}] = events(:backup_destination_changed)
    end

    test "where a destination writes is read-only, and a forged change is not saved", %{
      conn: conn,
      root: root
    } do
      put_backups(local_destination_roots: [root])
      path = Path.join(root, "nas")

      row =
        Backups.create_backup_destination!(
          %{name: "NAS", kind: "local", settings: %{"path" => path}},
          actor: platform_admin()
        )

      lv = mount(conn)
      lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()

      assert has_element?(
               lv,
               "input#destination-#{row.id}-path[readonly][data-locked=true][value='#{path}']"
             )

      render_submit(lv, "save", %{
        "destination" => %{
          "name" => "NAS 2",
          "enabled" => "true",
          "prune" => "true",
          "settings" => %{"path" => Path.join(root, "elsewhere")}
        }
      })

      assert %{name: "NAS 2", settings: %{"path" => ^path}} = stored(row.id)
    end
  end

  describe "the list" do
    test "the env destination is read-only, with where it comes from", %{conn: conn} do
      put_backups(rclone_remote: "offsite:kiln/backups")
      lv = mount(conn)

      assert has_element?(lv, "#backup-destination-env", "offsite:kiln/backups")

      assert has_element?(
               lv,
               "#backup-destination-env [data-role=source]",
               "From BACKUP_RCLONE_REMOTE — change it in the server's environment"
             )

      # Read-only: a Test (#2952), nothing that changes it.
      assert has_element?(lv, "#backup-destination-env button[data-role=test]", "Test")

      for role <- ~w(edit toggle up down delete) do
        refute has_element?(lv, "#backup-destination-env [data-role=#{role}]")
      end

      refute has_element?(lv, "#backup-destinations-empty")
    end

    test "the Prunes badge shows only where a pass would prune; otherwise why not (#2950)", %{
      conn: conn
    } do
      pruned = fake!(%{name: "Pruned"})
      unpruned = fake!(%{name: "Unpruned", prune: false})
      # Retention never runs on a disabled destination: no prune badge at all.
      disabled = fake!(%{name: "Disabled", enabled: false})

      lv = mount(conn)
      pruned_row = "#backup-destination-#{pruned.id}"

      assert has_element?(lv, "#{pruned_row} [data-role=prunes]", "Prunes its old backups")
      refute has_element?(lv, "#{pruned_row} [data-role=prune-blocked]")

      for role <- ~w(prunes prune-blocked), row <- [unpruned, disabled] do
        refute has_element?(lv, "#backup-destination-#{row.id} [data-role=#{role}]")
      end

      # A plugin's location can't be told apart from the env remote: retention
      # skips it, and the badge says so rather than "Prunes".
      put_backups(rclone_remote: "offsite:kiln/backups")
      lv = mount(conn)

      refute has_element?(lv, "#{pruned_row} [data-role=prunes]")

      assert has_element?(
               lv,
               "#{pruned_row} [data-role=prune-blocked]",
               "Not pruned: it can't be compared with BACKUP_RCLONE_REMOTE"
             )

      refute has_element?(lv, "#backup-destination-#{unpruned.id} [data-role=prune-blocked]")
      refute has_element?(lv, "#backup-destination-#{disabled.id} [data-role=prune-blocked]")
    end

    test "a plugin's destination beside another plugin's says why it isn't pruned (#3864)", %{
      conn: conn
    } do
      LocatedDestinations.install!([Located, LocatedOther])

      own =
        fake!(%{kind: "located_test", settings: %{"store" => "eu-1", "path" => "kiln"}})

      fake!(%{kind: "located_other_test", settings: %{"store" => "x"}, enabled: false})

      assert has_element?(
               mount(conn),
               "#backup-destination-#{own.id} [data-role=prune-blocked]",
               "Not pruned: another plugin's destination, or one of this kind whose " <>
                 "location can't be told, may write to the same place"
             )
    end

    test "plugins that don't say where they write hold the page up for one deadline, and " <>
           "aren't pruned (#3864)",
         %{conn: conn} do
      LocatedDestinations.install!([Located], callback_timeout_ms: 300)

      # Seeded: a save asks the plugin, and is refused.
      rows =
        for n <- 1..8 do
          Ash.Seed.seed!(KilnCMS.Backups.DestinationConfig, %{
            name: "Slow #{n}",
            kind: "located_test",
            settings: %{"store" => "eu-1", "path" => "p#{n}", "location_mode" => "sleep"},
            enabled: true,
            prune: true
          })
        end

      conn = log_in(conn, platform_admin())
      {micros, {:ok, lv, _html}} = :timer.tc(fn -> live(conn, @path) end)

      # The page is loaded twice (the request, then the socket). One deadline
      # per row would be 4.8 s of waiting alone.
      assert micros < 4_000_000

      for row <- rows do
        assert has_element?(
                 lv,
                 "#backup-destination-#{row.id} [data-role=prune-blocked]",
                 "Not pruned: its plugin didn't say in time where it writes"
               )
      end
    end

    test "a plugin that doesn't answer: the others render, and the page says which it is (#4043)",
         %{conn: conn} do
      alias KilnCMS.Test.MuteDestinations
      alias KilnCMS.Test.MuteDestinations.{Chatty, Mute}

      MuteDestinations.install!([Chatty, Mute], callback_timeout_ms: 300)
      chatty = fake!(%{kind: "chatty_test", settings: %{}})
      mute = fake!(%{kind: "mute_test", settings: %{"store" => "eu-1"}})
      conn = log_in(conn, platform_admin())

      refute conn |> live(@path) |> elem(1) |> has_element?("#destinations-unread")

      for callback <- [:kind, :supports, :fields, :label],
          {mode, said} <- [
            sleep: "didn't answer in time",
            raise: "failed",
            exit: "failed",
            malformed: "failed"
          ] do
        MuteDestinations.mute!(Mute, callback, mode)
        MuteDestinations.asked()
        {:ok, lv, _html} = live(conn, @path)
        # The page's two renders, however many rows and callbacks there are.
        assert Enum.count(MuteDestinations.asked(), &(&1 == {Mute, callback})) <= 2

        assert has_element?(lv, "#destinations-unread li", inspect(Mute))
        assert has_element?(lv, "#destinations-unread li", "#{callback}/0 #{said}")

        assert has_element?(
                 lv,
                 "#backup-destination-#{chatty.id} [data-role=prunes]"
               )

        assert has_element?(lv, "#backup-destination-#{chatty.id}", "The chatty_test store")

        row = "#backup-destination-#{mute.id}"
        refute has_element?(lv, row, "not installed")

        if callback in [:kind, :supports] do
          refute has_element?(lv, "#{row} [data-role=prunes]")

          assert has_element?(
                   lv,
                   "#{row} [data-role=prune-blocked]",
                   "Not pruned: a plugin didn't say in time, or failed"
                 )
        else
          assert has_element?(lv, "#{row} [data-role=prunes]")
        end

        MuteDestinations.mute!(Mute, callback, nil)
      end

      # What it crashed with is the log's.
      MuteDestinations.mute!(Mute, :supports, :raise)
      refute conn |> live(@path) |> elem(2) =~ "supports broke"
      assert MuteDestinations.did() == []
    end

    test "while a plugin's fields can't be read, Edit renames and stops pruning, and keeps the " <>
           "settings (#4043)",
         %{conn: conn} do
      alias KilnCMS.Test.MuteDestinations
      alias KilnCMS.Test.MuteDestinations.Mute

      MuteDestinations.install!([Mute], callback_timeout_ms: 300)
      row = fake!(%{kind: "mute_test", settings: %{"store" => "eu-1"}})
      lv = mount(conn)
      MuteDestinations.mute!(Mute, :fields, :sleep)

      lv |> element("#backup-destination-#{row.id} button[phx-click=edit]") |> render_click()
      assert has_element?(lv, "#destination-fields-unread")

      lv
      |> form("#destination-form", destination: %{name: "Renamed", prune: "false"})
      |> render_submit()

      stored = Backups.get_backup_destination!(row.id, actor: Backups.system())
      assert %{name: "Renamed", prune: false, settings: %{"store" => "eu-1"}} = stored
    end

    test "a disabled destination inside an enabled one blocks it, as bin/backup prune says " <>
           "(#3459)",
         %{conn: conn, root: root} do
      put_backups(local_destination_roots: [root])
      site = Path.join(root, "site")
      inner = Path.join(site, "inner")
      File.mkdir_p!(inner)

      outer =
        Backups.create_backup_destination!(
          %{name: "Outer", kind: "local", settings: %{"path" => site}},
          actor: platform_admin()
        )

      # Seeded: the create validation refuses an overlapping place.
      disabled =
        Ash.Seed.seed!(KilnCMS.Backups.DestinationConfig, %{
          name: "Inner",
          kind: "local",
          settings: %{"path" => inner},
          enabled: false
        })

      lv = mount(conn)
      row = "#backup-destination-#{outer.id}"

      refute has_element?(lv, "#{row} [data-role=prunes]")

      assert has_element?(
               lv,
               "#{row} [data-role=prune-blocked]",
               "Not pruned: it overlaps another destination"
             )

      refute has_element?(lv, "#backup-destination-#{disabled.id} [data-role=prune-blocked]")

      # The command line reports the same state from the same function.
      {0, output} =
        KilnCMS.Backups.CLI.main(["prune", "--json"],
          retention: fn _dir, _opts ->
            {:ok, %{plan: %{delete: [], keep: [], last_good: %{db: nil, media: nil}}}}
          end
        )

      %{"destinations" => [reported]} = Jason.decode!(IO.iodata_to_binary(output))

      assert %{"name" => "Outer", "state" => "blocked", "reason_code" => "destination_overlap"} =
               reported
    end

    test "two S3 destinations with a bucket of the same name on different hosts are not " <>
           "pruned (#3088)",
         %{conn: conn} do
      rows =
        for endpoint <- ["https://s3.amazonaws.com", "https://s3.us-east-1.amazonaws.com"] do
          fake!(%{
            kind: "s3",
            settings: %{
              "endpoint" => endpoint,
              "region" => "us-east-1",
              "bucket" => "kiln",
              "prefix" => "site"
            },
            secrets: %{"access_key_id" => "AKIDTEST", "secret_access_key" => "s3-secret-test"}
          })
        end

      lv = mount(conn)

      for row <- rows do
        refute has_element?(lv, "#backup-destination-#{row.id} [data-role=prunes]")

        assert has_element?(
                 lv,
                 "#backup-destination-#{row.id} [data-role=prune-blocked]",
                 "Not pruned: another S3 destination uses a bucket of the same name; " <>
                   "the app can't tell whether it is the same store"
               )
      end
    end

    test "the env destination says its pruning is off by default", %{conn: conn} do
      put_backups(rclone_remote: "offsite:kiln/backups")
      lv = mount(conn)

      assert has_element?(
               lv,
               "#backup-destination-env [data-role=env-prune]",
               "The app doesn't prune it: BACKUP_RCLONE_REMOTE_PRUNE is off."
             )

      refute has_element?(lv, "#backup-destination-env [data-role=prunes]")
    end

    test "with BACKUP_RCLONE_REMOTE_PRUNE on, the env destination prunes, or says why not", %{
      conn: conn
    } do
      put_backups(rclone_remote: "offsite:kiln/backups", rclone_remote_prune: true)
      lv = mount(conn)

      assert has_element?(lv, "#backup-destination-env [data-role=prunes]")

      assert has_element?(
               lv,
               "#backup-destination-env [data-role=env-prune]",
               "In-app backups delete the old backups they sent here"
             )

      # Any stored destination it can't be told apart from blocks it, a
      # disabled one included.
      fake!(%{enabled: false})
      lv = mount(conn)

      refute has_element?(lv, "#backup-destination-env [data-role=prunes]")

      assert has_element?(
               lv,
               "#backup-destination-env [data-role=prune-blocked]",
               "BACKUP_RCLONE_REMOTE_PRUNE is on, but nothing is pruned here: " <>
                 "a destination's location can't be told"
             )
    end

    test "a connection-string env remote's credentials never reach the page", %{conn: conn} do
      put_backups(rclone_remote: ":s3,access_key_id=AKIAEXAMPLE,secret_access_key=hunter2:bucket")
      {:ok, _lv, html} = conn |> log_in(platform_admin()) |> live(@path)

      refute html =~ "hunter2"
      refute html =~ "AKIAEXAMPLE"
    end

    test "disable and enable: flashed, persisted and audited", %{conn: conn} do
      row = fake!()
      lv = mount(conn)

      assert lv |> element("#backup-destination-#{row.id} [data-role=toggle]") |> render_click() =~
               "Destination disabled."

      refute stored(row.id).enabled
      assert has_element?(lv, "#backup-destination-#{row.id} [data-role=disabled]")

      assert lv |> element("#backup-destination-#{row.id} [data-role=toggle]") |> render_click() =~
               "Destination enabled."

      assert stored(row.id).enabled

      assert [_, _] = changed = events(:backup_destination_changed)
      assert Enum.all?(changed, &(&1.metadata["changed"] == "enabled"))
    end

    test "delete asks first, then deletes and audits", %{conn: conn} do
      row = fake!()
      lv = mount(conn)

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=delete][data-confirm*='#{row.name}']"
             )

      assert lv |> element("#backup-destination-#{row.id} [data-role=delete]") |> render_click() =~
               "Destination deleted."

      assert all_destinations() == []
      assert [%{target_id: target}] = events(:backup_destination_deleted)
      assert target == row.id
    end

    test "reorder moves a destination and records each position written", %{conn: conn} do
      a = fake!(%{name: "A"})
      b = fake!(%{name: "B"})
      lv = mount(conn)

      # Both start at position 0, by creation: A first.
      refute has_element?(lv, "#backup-destination-#{a.id} [data-role=up]")
      lv |> element("#backup-destination-#{a.id} [data-role=down]") |> render_click()

      assert ["B", "A"] = Enum.map(all_destinations(), & &1.name)
      assert has_element?(lv, "#backup-destination-#{a.id} [data-role=up]")
      refute has_element?(lv, "#backup-destination-#{a.id} [data-role=down]")

      # B moved to 0 is no change; A to 1 is.
      assert [%{target_id: target, metadata: %{"changed" => "position"}}] =
               events(:backup_destination_changed)

      assert target == a.id
      assert b.position == 0
    end

    test "a destination deleted in another tab is a flash, not a crash", %{conn: conn} do
      row = fake!()
      lv = mount(conn)
      Backups.destroy_backup_destination!(row, actor: platform_admin())

      assert lv |> element("#backup-destination-#{row.id} [data-role=toggle]") |> render_click() =~
               "That destination no longer exists."

      refute has_element?(lv, "#backup-destination-#{row.id}")
    end
  end

  describe "other backup directories" do
    setup %{tmp_dir: tmp} do
      {:ok, own} = KilnCMS.Backups.DirId.local(Path.join(tmp, "backups"))
      %{own: own}
    end

    # An in-app run of backup directory `dir_id` that reached `row`.
    defp sent!(row, dir_id, stamp) do
      Backups.start_run!(
        %{
          stamp: stamp,
          trigger: "manual",
          started_at: ~U[2026-11-01 03:00:00Z],
          dir_id: dir_id,
          destinations: [%{key: "dest:" <> row.id, status: :ok}]
        },
        actor: Backups.system()
      )
      |> Backups.finish_run!(%{}, actor: Backups.system())
    end

    test "lists another directory's backups, and ticking it lets this server prune them", %{
      conn: conn,
      own: own
    } do
      row = fake!()
      retired = Ecto.UUID.generate()
      sent!(row, retired, "20261101-030000")
      sent!(row, retired, "20261102-030000")
      # This server's own are not listed.
      sent!(row, own, "20261103-030000")

      lv = mount(conn)
      render_async(lv, 2_000)

      form = "#adopt-#{row.id}-#{retired}"
      assert has_element?(lv, "#other-dirs-#{row.id} summary", "(1)")
      assert has_element?(lv, form, "2 backups, the last on 2026-11-01 03:00 UTC")
      assert has_element?(lv, form, "only if that server is retired")
      refute has_element?(lv, "#adopt-#{row.id}-#{own}")
      refute has_element?(lv, "#{form} input[type=checkbox][checked]")
      # Saved on change, so a reconnect must not replay it (#2782).
      assert has_element?(lv, ~s(#{form}[phx-auto-recover="ignore"]))

      lv
      |> form(form)
      |> render_change(%{"destination" => row.id, "dir" => retired, "adopt" => "true"})

      assert render(lv) =~ "This server now prunes that backup directory&#39;s backups there."
      assert [%{"dir_id" => ^retired, "adopted_by" => [^own]}] = stored(row.id).adoptions

      assert KilnCMS.Backups.DestinationConfig.owners(own, stored(row.id).adoptions) == [
               own,
               retired
             ]

      assert [_] = events(:backup_destination_adoptions_changed)

      render_async(lv, 2_000)
      assert has_element?(lv, "#{form} input[type=checkbox][checked]")

      lv
      |> form(form)
      |> render_change(%{"destination" => row.id, "dir" => retired, "adopt" => "false"})

      assert stored(row.id).adoptions == []
    end

    test "a directory a running server reports isn't offered, and a forged one is refused", %{
      conn: conn
    } do
      row = fake!()
      peer = Ecto.UUID.generate()
      put_backups(live_beats_reader: fn _ -> {:ok, [%{dir_id: peer, last_dir_id: nil}]} end)
      sent!(row, peer, "20261101-030000")

      lv = mount(conn)
      render_async(lv, 2_000)

      refute has_element?(lv, "#other-dirs-#{row.id}")

      render_click(lv, "adopt", %{"destination" => row.id, "dir" => peer, "adopt" => "true"})
      assert render(lv) =~ "Nothing was changed"

      render_click(lv, "adopt", %{"destination" => row.id, "dir" => "../etc", "adopt" => "true"})
      assert stored(row.id).adoptions == []
      assert events(:backup_destination_adoptions_changed) == []
    end

    test "when they can't be read, the row says so", %{conn: conn} do
      row = fake!()
      put_backups(live_beats_reader: fn _ -> {:error, :connection_refused} end)

      lv = mount(conn)
      render_async(lv, 2_000)

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=other-dirs-error]",
               "Couldn't read which other backup directories"
             )
    end

    test "a destination with no other directory's backups shows no list", %{conn: conn} do
      row = fake!()
      lv = mount(conn)
      render_async(lv, 2_000)
      refute has_element?(lv, "#other-dirs-#{row.id}")
    end
  end

  describe "Test" do
    test "a passing test says so, with the node, on the row and in a flash", %{conn: conn} do
      row = fake!()
      lv = mount(conn)

      lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "the test passed"

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=last-test]",
               "Last test passed"
             )

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=last-test]",
               to_string(node())
             )

      assert [_] = events(:backup_destination_tested)
    end

    test "a failing test shows the error, redacted of the secret", %{conn: conn} do
      row = fake!(%{settings: %{"mode" => "ok", "test_mode" => "fail"}})
      lv = mount(conn)

      lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()
      html = render_async(lv, 2_000)

      refute html =~ @secret
      assert html =~ "the test failed"

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=last-test]",
               "the store refused"
             )

      refute stored(row.id).last_test_ok
    end

    test "one test at a time per destination: a second click while it runs does nothing", %{
      conn: conn
    } do
      row = fake!(%{settings: %{"mode" => "ok", "test_mode" => "sleep", "sleep_ms" => 300}})
      lv = mount(conn)

      lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()

      assert has_element?(
               lv,
               "#backup-destination-#{row.id} [data-role=test][disabled]",
               "Testing…"
             )

      # A forged second click (the button is disabled) starts nothing.
      render_click(lv, "test", %{"id" => row.id})

      render_async(lv, 2_000)
      assert [_] = events(:backup_destination_tested)
      refute has_element?(lv, "#backup-destination-#{row.id} [data-role=test][disabled]")
    end
  end

  # #3084: only a kind whose uploads resume says so.
  test "a kind that can't resume has no resume hint", %{conn: conn} do
    lv = mount(conn)
    lv |> element("#destination-new") |> render_click()
    lv |> element("#destination-kind-rclone") |> render_click()

    assert has_element?(lv, "#destination-form")
    refute has_element?(lv, "#destination-resume-hint")
    refute has_element?(lv, "#destination-s3-hint")
  end

  # #2952: Kiln's own adapters' labels are translated; a plugin's stay as
  # it names its fields.
  describe "field labels" do
    test "Kiln's own adapters' labels are translated", %{conn: conn} do
      lv = mount(conn, platform_admin(), "fr")
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-s3") |> render_click()

      for {name, label} <- [
            {"endpoint", "Point de terminaison"},
            {"region", "Région"},
            {"bucket", "Bucket"},
            {"prefix", "Préfixe"},
            {"path_style", "Adressage par chemin"},
            {"access_key_id", "ID de clé d’accès"},
            {"secret_access_key", "Clé d’accès secrète"}
          ] do
        assert has_element?(lv, "label[for=destination-new-#{name}]", label)
      end

      assert has_element?(lv, "#destination-resume-hint", "Les téléversements reprennent")
      assert has_element?(lv, "#destination-new-path_style-hint", "BACKUP_S3_PRIVATE_HOSTS")
      lv |> element("#destination-form-panel button", "Annuler") |> render_click()

      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-rclone") |> render_click()
      assert has_element?(lv, "label[for=destination-new-remote_name]", "Nom du remote")
      assert has_element?(lv, "label[for=destination-new-path]", "Chemin")
    end

    test "a plugin's fields are its names, humanized, in every locale", %{conn: conn} do
      lv = mount(conn, platform_admin(), "fr")
      lv |> element("#destination-new") |> render_click()
      lv |> element("#destination-kind-fake") |> render_click()

      assert has_element?(lv, "label[for=destination-new-mode]", "Mode")
      assert has_element?(lv, "label[for=destination-new-token]", "Token")
    end
  end

  # #2952: a form opened before another save doesn't write over it.
  describe "a stale form" do
    test "a Save after another change is refused, says so, and saves nothing", %{conn: conn} do
      row = fake!(%{name: "Offsite"})
      lv = mount(conn)
      lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()

      # Another tab disables it meanwhile.
      Backups.update_backup_destination!(row, %{enabled: false}, actor: platform_admin())

      lv
      |> form("#destination-form", destination: %{name: "Renamed", enabled: "true"})
      |> render_submit()

      assert has_element?(
               lv,
               "#destination-form-errors",
               "This destination was changed since you opened it, so nothing was saved."
             )

      assert %{name: "Offsite", enabled: false} = stored(row.id)
      assert [%{metadata: %{"changed" => "enabled"}}] = events(:backup_destination_changed)

      # Opened again, it saves.
      lv |> element("#destination-form-panel button", "Cancel") |> render_click()
      lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()

      assert lv
             |> form("#destination-form", destination: %{name: "Renamed"})
             |> render_submit() =~ "Destination saved."

      assert %{name: "Renamed", enabled: false} = stored(row.id)
    end

    test "moving rows while the form is open doesn't make it stale", %{conn: conn} do
      a = fake!(%{name: "A"})
      b = fake!(%{name: "B"})
      lv = mount(conn)
      lv |> element("#backup-destination-#{a.id} [data-role=edit]") |> render_click()

      # Moving B up renumbers both, the edited A included.
      lv |> element("#backup-destination-#{b.id} [data-role=up]") |> render_click()
      assert ["B", "A"] = Enum.map(all_destinations(), & &1.name)
      assert stored(a.id).position == 1

      assert lv
             |> form("#destination-form", destination: %{name: "A renamed"})
             |> render_submit() =~ "Destination saved."

      assert %{name: "A renamed", position: 1} = stored(a.id)
    end

    test "a Test while the form is open doesn't make it stale", %{conn: conn} do
      row = fake!()
      lv = mount(conn)
      lv |> element("#backup-destination-#{row.id} [data-role=edit]") |> render_click()
      lv |> element("#backup-destination-#{row.id} [data-role=test]") |> render_click()
      render_async(lv, 2_000)

      assert lv
             |> form("#destination-form", destination: %{name: "After the test"})
             |> render_submit() =~ "Destination saved."

      assert %{name: "After the test"} = stored(row.id)
    end
  end

  # #2952: the env destination's Test, as a stored Rclone one's, never
  # showing the remote's credentials.
  describe "Test on the env destination" do
    setup %{tmp_dir: tmp} do
      path = System.get_env("PATH")
      on_exit(fn -> System.put_env("PATH", path) end)
      %{tmp: tmp}
    end

    test "a passing test says so on the row and in a flash, and records nothing", %{
      conn: conn,
      tmp: tmp
    } do
      fake_rclone!(tmp, [])
      put_backups(rclone_remote: "offsite:kiln/backups")
      lv = mount(conn)

      lv |> element("#backup-destination-env [data-role=test]") |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "offsite:kiln/backups: the test passed"

      assert has_element?(
               lv,
               "#backup-destination-env [data-role=last-test]",
               "Last test passed"
             )

      refute has_element?(lv, "#backup-destination-env [data-role=test][disabled]")
      assert events(:backup_destination_tested) == []
    end

    test "a failing test shows the error, without the remote's credentials", %{
      conn: conn,
      tmp: tmp
    } do
      fake_rclone!(tmp, fail?: true)

      put_backups(
        rclone_remote: ":s3,access_key_id=AKIAENVFORM,secret_access_key=hunter2envform:bucket"
      )

      lv = mount(conn)
      lv |> element("#backup-destination-env [data-role=test]") |> render_click()
      html = render_async(lv, 2_000)

      assert html =~ "the test failed"
      assert has_element?(lv, "#backup-destination-env [data-role=last-test]", "copyto refused")
      refute html =~ "AKIAENVFORM"
      refute html =~ "hunter2envform"
    end
  end

  # Part of #2231: the setup page links here as `?new=<kind>&return=setup`.
  describe "the hand-off from the setup page" do
    defp handoff(conn, query, user \\ platform_admin()) do
      {:ok, lv, _html} = conn |> log_in(user) |> live(@path <> query)
      lv
    end

    defp submit_new(lv, attrs \\ %{}) do
      lv
      |> form("#destination-form",
        destination:
          Map.merge(
            %{name: "From setup", settings: %{mode: "ok"}, secrets: %{token: @secret}},
            attrs
          )
      )
      |> render_submit()
    end

    test "?new=<kind> opens that kind's form, with the way back", %{conn: conn} do
      lv = handoff(conn, "?new=fake&return=setup")

      assert has_element?(lv, "#destination-form")
      assert has_element?(lv, "#destination-new-mode")
      assert has_element?(lv, "#destinations-from-setup")
      assert has_element?(lv, "#destinations-back-to-setup[href='/editor/backups/setup']")
    end

    test "a kind this page doesn't offer opens nothing" do
      # Local is installed but offered only where BACKUP_LOCAL_DESTINATION_ROOTS allows.
      for kind <- ["nope", "local", "../fake", ""] do
        lv = handoff(build_conn(), "?" <> URI.encode_query(%{new: kind, return: "setup"}))

        refute has_element?(lv, "#destination-form"), kind
        refute has_element?(lv, "#destination-kind-fake"), kind
      end
    end

    test "a save that leaves an enabled destination goes back to setup", %{conn: conn} do
      lv = handoff(conn, "?new=fake&return=setup")

      assert {:error, {:live_redirect, %{to: "/editor/backups/setup"}}} = submit_new(lv)
      assert %{"info" => "Destination added."} = assert_redirect(lv, "/editor/backups/setup")
      assert [%{name: "From setup", enabled: true}] = all_destinations()
    end

    test "a refused save stays on the form", %{conn: conn} do
      lv = handoff(conn, "?new=fake&return=setup")

      submit_new(lv, %{settings: %{}})
      assert has_element?(lv, "#destination-form", "mode is required")
      assert all_destinations() == []
    end

    test "a destination saved disabled stays here until it is enabled", %{conn: conn} do
      lv = handoff(conn, "?new=fake&return=setup")

      assert submit_new(lv, %{enabled: "false"}) =~ "Destination added."
      assert [%{enabled: false} = row] = all_destinations()

      assert {:error, {:live_redirect, %{to: "/editor/backups/setup"}}} =
               render_click(lv, "toggle", %{"id" => row.id})
    end

    test "any other return is ignored: the admin stays here" do
      for return <- ["/editor/accounts", "https://evil.example", "Setup", "setup/"] do
        lv = handoff(build_conn(), "?" <> URI.encode_query(%{new: "fake", return: return}))

        refute has_element?(lv, "#destinations-from-setup"), return

        assert submit_new(lv, %{name: "Kept #{System.unique_integer([:positive])}"}) =~
                 "Destination added."
      end
    end

    test "a later patch never reopens a form the admin closed", %{conn: conn} do
      lv = handoff(conn, "?new=fake&return=setup")
      render_click(lv, "cancel", %{})
      refute has_element?(lv, "#destination-form")

      render_patch(lv, @path <> "?new=fake&return=setup")
      refute has_element?(lv, "#destination-form")
      refute has_element?(lv, "#destination-kind-fake")
    end

    test "under a shared origin the form is not opened", %{conn: conn} do
      Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
        name: "Second #{System.unique_integer([:positive])}",
        slug: "handoff-#{System.unique_integer([:positive])}",
        status: :active
      })

      lv = handoff(conn, "?new=fake&return=setup")

      refute has_element?(lv, "#destination-form")
      refute has_element?(lv, "#destination-kind-fake")
      assert render(lv) =~ "That&#39;s off while the console shares its address"
    end
  end
end
