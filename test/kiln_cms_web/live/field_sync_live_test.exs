defmodule KilnCMSWeb.FieldSyncLiveTest do
  @moduledoc """
  The field-definition sync screen (#2438, `/editor/fields/sync`): admin only,
  upload limits, a preview that writes nothing, separate prune / data-loss
  confirmations, an apply that refuses a plan that moved, and its audit event.
  """
  use KilnCMSWeb.ConnCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FieldSync
  alias KilnCMS.FixturePlugin.FieldTypes.Exploding

  @password "password1234!"

  defp rating_doc(extra \\ []) do
    fields =
      [%{"name" => "rating", "label" => "Rating", "field_type" => "integer"}] ++ extra

    %{
      "format" => "kiln-field-definitions",
      "version" => 1,
      "owners" => [%{"kind" => "compiled", "type" => "post", "fields" => fields}]
    }
  end

  defp upload(lv, doc, name \\ "fields.json") do
    content = if is_binary(doc), do: doc, else: Jason.encode!(doc)

    file_input(lv, "#sync-upload-form", :definitions, [
      %{name: name, content: content, type: "application/json"}
    ])
  end

  defp preview(lv, doc, name \\ "fields.json") do
    lv |> upload(doc, name) |> render_upload(name)
    lv |> form("#sync-upload-form") |> render_submit()
    render_async(lv, 2_000)
  end

  defp flags(lv, flags) do
    lv |> form("#sync-flags", flags) |> render_change()
    render_async(lv, 2_000)
  end

  defp apply!(lv) do
    lv |> element("#sync-apply") |> render_click()
    render_async(lv, 2_000)
  end

  defp audited(admin, org) do
    KilnCMS.Security.list_events!(actor: admin, tenant: org.id, page: [limit: 50])
    |> Map.get(:results)
    |> Enum.filter(&(&1.type == :org_setting_changed))
  end

  # As when the browser goes away.
  defp leave(lv) do
    Process.flag(:trap_exit, true)
    GenServer.stop(lv.pid, {:shutdown, :closed})
  end

  defp names(admin),
    do: admin |> then(&CMS.field_definitions_for!(:post, actor: &1)) |> Enum.map(& &1.name)

  setup %{conn: conn} do
    admin = authed_user(:admin)
    org = Accounts.get_organization!(Accounts.default_org_id(), authorize?: false)
    {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/fields/sync")
    %{admin: admin, lv: lv, org: org}
  end

  test "an anonymous visitor is sent to sign-in and an editor is turned away", %{conn: conn} do
    assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/fields/sync")

    assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
             conn |> log_in(authed_user(:editor)) |> live(~p"/editor/fields/sync")
  end

  test "the fields screen links to it", %{conn: conn, admin: admin} do
    {:ok, _lv, html} = conn |> log_in(admin) |> live(~p"/editor/fields")
    assert html =~ "fields-sync-link"
  end

  describe "upload limits" do
    test "a file that is not .json is refused", %{lv: lv} do
      assert {:error, [[_ref, :not_accepted]]} =
               lv |> upload(rating_doc(), "fields.txt") |> render_upload("fields.txt")
    end

    test "a file over 2 MB is refused", %{lv: lv} do
      big = String.duplicate(" ", 2_100_000)
      assert {:error, [[_ref, :too_large]]} = lv |> upload(big) |> render_upload("fields.json")
    end

    test "content that is not a JSON object is refused by content, not name", %{lv: lv} do
      html = preview(lv, "[1, 2]")
      assert html =~ "not a JSON object"
      refute has_element?(lv, "#sync-preview")
    end

    test "a JSON object that is not a field-definitions file is reported by the import", %{lv: lv} do
      html = preview(lv, %{"hello" => "world"})
      assert html =~ "not a kiln-field-definitions document"
      assert has_element?(lv, "#sync-errors")
      refute has_element?(lv, "#sync-ask-apply:not([disabled])")
    end
  end

  describe "preview and apply" do
    test "the preview writes nothing and apply needs the confirm step", %{lv: lv, admin: admin} do
      html = preview(lv, rating_doc())

      assert html =~ "post.rating"
      assert html =~ "1 to create"
      refute "rating" in names(admin)

      # The confirm button does not exist until "Apply…" is pressed.
      refute has_element?(lv, "#sync-apply")
      lv |> element("#sync-ask-apply") |> render_click()
      assert has_element?(lv, "#sync-confirm")
      refute "rating" in names(admin)

      html = apply!(lv)
      assert html =~ "Field definitions applied."
      assert "rating" in names(admin)
    end

    test "a successful apply is audited with its counts", %{lv: lv, admin: admin, org: org} do
      preview(lv, rating_doc())
      lv |> element("#sync-ask-apply") |> render_click()
      apply!(lv)

      assert [event] = audited(admin, org)
      assert event.metadata["setting"] == "field_definitions"
      assert event.metadata["created"] == 1
      assert event.metadata["prune"] == false
      assert event.actor_id == admin.id
    end

    test "an apply refuses a plan that moved since the preview", %{lv: lv, admin: admin} do
      preview(lv, rating_doc())
      lv |> element("#sync-ask-apply") |> render_click()

      # Another admin creates the same field after the preview was shown.
      CMS.create_field_definition!(
        %{content_type: :post, name: "rating", label: "Rating", field_type: :integer},
        actor: admin
      )

      html = apply!(lv)
      assert html =~ "changed since this preview"
      refute has_element?(lv, "#sync-confirm")
      refute html =~ "Field definitions applied."
      assert Enum.count(names(admin), &(&1 == "rating")) == 1
    end
  end

  describe "separate confirmations" do
    setup %{admin: admin} do
      CMS.create_field_definition!(
        %{content_type: :post, name: "old", label: "Old", field_type: :string},
        actor: admin
      )

      CMS.create_post!(
        %{
          title: "T",
          slug: "fs-#{System.unique_integer([:positive])}",
          custom_fields: %{"old" => "x"}
        },
        actor: admin
      )

      :ok
    end

    test "a field the file does not list stays unless prune is confirmed", %{lv: lv, admin: admin} do
      html = preview(lv, rating_doc())
      assert html =~ "Not in the file (kept)"
      refute html =~ "Delete</span>"

      flags(lv, %{"prune" => "true"})
      # Holding data, so deleting it is refused until data loss is allowed too.
      assert has_element?(lv, "#sync-blocked", "post.old")
      assert has_element?(lv, "#sync-ask-apply[disabled]")
      assert "old" in names(admin)

      flags(lv, %{"prune" => "true", "allow_data_loss" => "true"})

      refute has_element?(lv, "#sync-ask-apply[disabled]")

      lv |> element("#sync-ask-apply") |> render_click()
      assert render(lv) =~ "You confirmed deleting fields"
      assert render(lv) =~ "You confirmed changes that drop stored values"
      apply!(lv)

      refute "old" in names(admin)
      assert "rating" in names(admin)
    end

    test "allowing data loss alone deletes nothing and changing a flag cancels the confirm", %{
      lv: lv,
      admin: admin
    } do
      preview(lv, rating_doc())
      lv |> element("#sync-ask-apply") |> render_click()
      assert has_element?(lv, "#sync-confirm")

      flags(lv, %{"allow_data_loss" => "true"})
      refute has_element?(lv, "#sync-confirm")

      lv |> element("#sync-ask-apply") |> render_click()
      apply!(lv)
      assert "old" in names(admin)
    end

    test "a new file starts with both confirmations off", %{lv: lv} do
      preview(lv, rating_doc())

      flags(lv, %{"prune" => "true", "allow_data_loss" => "true"})

      preview(lv, rating_doc())

      refute has_element?(lv, "#sync-flags input[name=prune][checked]")
      refute has_element?(lv, "#sync-flags input[name=allow_data_loss][checked]")
    end
  end

  describe "a file that changes a field's type (#3881)" do
    setup %{admin: admin} do
      field =
        CMS.create_field_definition!(
          %{content_type: :post, name: "rating", label: "Rating", field_type: :string},
          actor: admin
        )

      %{field: field}
    end

    defp rated!(admin, value) do
      CMS.create_post!(
        %{
          title: "T",
          slug: "fs-#{System.unique_integer([:positive])}",
          custom_fields: %{"rating" => value}
        },
        actor: admin
      )
    end

    defp type_of(field), do: CMS.get_field_definition!(field.id, authorize?: false).field_type

    defp retyped_to(type), do: put_in(rating_doc(), type_path(), type)

    defp type_path, do: ["owners", Access.at(0), "fields", Access.at(0), "field_type"]

    # Holds a conversion, or its count, at each value until the test lets it go.
    defp hold_casts do
      test = self()

      Process.put(Exploding.cast_key(), fn value ->
        send(test, {:casting, self()})

        receive do
          :go -> {:ok, value}
        end
      end)
    end

    test "applies without a flag when nothing is lost", %{lv: lv, admin: admin, field: field} do
      post = rated!(admin, "5")
      preview(lv, rating_doc())
      refute has_element?(lv, "#sync-blocked")
      assert type_of(field) == :string

      lv |> element("#sync-ask-apply") |> render_click()
      assert apply!(lv) =~ "Field definitions applied."
      assert type_of(field) == :integer
      assert CMS.get_post!(post.id, authorize?: false).custom_fields == %{"rating" => 5}
    end

    test "shows what it would lose, and applies once that is allowed", ctx do
      %{lv: lv, admin: admin, field: field} = ctx
      for value <- ["five", "six", "007"], do: rated!(admin, value)
      preview(lv, rating_doc())

      assert has_element?(lv, "#sync-blocked", "2 values can't be converted and will be removed.")
      assert has_element?(lv, "#sync-blocked", "1 value will be changed for good")
      assert has_element?(lv, "#sync-blocked", "3 documents are affected.")
      assert has_element?(lv, "#sync-ask-apply[disabled]")

      flags(lv, %{"allow_data_loss" => "true"})
      assert type_of(field) == :string
      lv |> element("#sync-ask-apply") |> render_click()

      # Counted again before it is written: more to lose is another plan.
      rated!(admin, "seven")
      assert apply!(lv) =~ "changed since this preview"
      render_async(lv, 2_000)
      assert has_element?(lv, "#sync-blocked", "3 values can't be converted")
      assert type_of(field) == :string

      lv |> element("#sync-ask-apply") |> render_click()
      assert apply!(lv) =~ "Field definitions applied."
      assert type_of(field) == :integer
    end

    test "one that can't be counted says why, and has no apply", ctx do
      %{lv: lv, admin: admin, field: field} = ctx
      rated!(admin, "sentinel")
      Process.put(Exploding.cast_key(), fn value -> raise ArgumentError, "bad #{value}" end)

      log =
        capture_log(fn ->
          preview(lv, retyped_to("exploding"))
          flags(lv, %{"allow_data_loss" => "true"})
        end)

      assert has_element?(lv, "#sync-errors", "can't be told")
      assert has_element?(lv, "#sync-ask-apply[disabled]")
      refute render(lv) =~ "sentinel"
      refute log =~ "sentinel"

      render_click(lv, "ask_apply", %{})
      refute has_element?(lv, "#sync-confirm")
      render_click(lv, "apply", %{})
      render_async(lv, 2_000)
      assert type_of(field) == :string
    end

    test "says it is at work, and takes no second press meanwhile", ctx do
      %{lv: lv, admin: admin, field: field} = ctx
      rated!(admin, "5")
      preview(lv, retyped_to("exploding"))
      lv |> element("#sync-ask-apply") |> render_click()

      hold_casts()
      lv |> element("#sync-apply") |> render_click()
      assert_receive {:casting, task}, 2_000
      assert has_element?(lv, "#sync-applying")
      assert has_element?(lv, "#sync-preview[inert]")
      refute has_element?(lv, "#sync-confirm")

      render_click(lv, "apply", %{})
      render_change(lv, "flags", %{"prune" => "true"})
      render_click(lv, "ask_apply", %{})
      refute has_element?(lv, "#sync-confirm")

      # Once for the count, once for the conversion, and no more.
      send(task, :go)
      assert_receive {:casting, ^task}, 2_000
      send(task, :go)
      assert render_async(lv, 2_000) =~ "Field definitions applied."
      refute_received {:casting, _pid}
      refute has_element?(lv, "#sync-job p")
      assert type_of(field) == :exploding
    end

    test "leaving the page does not stop an import, nor what follows it", ctx do
      %{lv: lv, admin: admin, field: field, org: org} = ctx
      post = admin |> rated!("5") |> CMS.publish_post!(%{}, actor: admin)
      KilnCMS.DataCase.drain_oban()
      preview(lv, retyped_to("exploding"))
      lv |> element("#sync-ask-apply") |> render_click()
      generation = KilnCMS.Cache.head_generation(org.id)

      hold_casts()
      lv |> element("#sync-apply") |> render_click()
      assert_receive {:casting, task}, 2_000
      assert has_element?(lv, "#sync-applying", "You can leave this page")
      leave(lv)

      done = Process.monitor(task)
      send(task, :go)
      assert_receive {:casting, ^task}, 2_000
      send(task, :go)
      assert_receive {:DOWN, ^done, _, _, :normal}, 5_000

      assert type_of(field) == :exploding
      assert_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => post.id})
      refute KilnCMS.Cache.head_generation(org.id) == generation
      assert [%{metadata: %{"updated" => 1}, actor_id: actor}] = audited(admin, org)
      assert actor == admin.id
    end

    # Called by hand, as in `KilnCMSWeb.FieldDefinitionRetypeTest`.
    test "a task that stops is reported", %{lv: lv} do
      preview(lv, rating_doc())
      %{socket: socket} = :sys.get_state(lv.pid)

      for stopped <- [{:exit, :killed}, {:ok, :stopped}] do
        job = {:preview, make_ref()}
        asked = Phoenix.Component.assign(socket, :job, job)

        assert {:noreply, %{assigns: assigns}} =
                 KilnCMSWeb.FieldSyncLive.handle_async(job, stopped, asked)

        assert {assigns.job, assigns.preview} == {nil, nil}
        assert assigns.file_error =~ "The preview stopped before it finished."

        # An answer to a preview that was replaced.
        assert {:noreply, ^asked} =
                 KilnCMSWeb.FieldSyncLive.handle_async({:preview, make_ref()}, stopped, asked)
      end
    end
  end

  test "FieldSync.digest ignores whether the report is a dry run", %{admin: admin} do
    {:ok, dry} = FieldSync.import_doc(rating_doc(), actor: admin)
    {:ok, applied} = FieldSync.import_doc(rating_doc(), actor: admin, apply?: true)
    assert FieldSync.digest(dry) == FieldSync.digest(applied)
  end

  defp authed_user(role) do
    email = "fsl-#{role}-#{System.unique_integer([:positive])}@example.com"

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

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end
end
