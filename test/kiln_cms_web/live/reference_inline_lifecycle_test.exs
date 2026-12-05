defmodule KilnCMSWeb.ReferenceInlineLifecycleTest do
  @moduledoc """
  An open record card learns at once that its record was trashed, purged or
  restored somewhere else (#3582), the way the editor learns it about its own
  document (#2529). Every trash here goes through the code interface, as the
  bulk bar, the API or a background sweep would, and the assertions read the
  page with no client event.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.ContentTypes
  alias KilnCMS.Collab

  @password "password123456"
  @gone "This record was moved to the trash or deleted"
  @restored "This record was restored from the trash"

  defp authed_user(role) do
    email = "ref-life-#{System.unique_integer([:positive])}@example.com"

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

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, name, target \\ "page") do
    CMS.create_field_definition!(
      %{
        content_type: :post,
        name: name,
        label: "Linked #{name}",
        field_type: :reference,
        target_type: target,
        multiple: true,
        edit_inline: true
      },
      actor: admin
    )
  end

  defp post_with!(admin, fields) do
    custom_fields =
      Map.new(fields, fn {field, records, type} ->
        {field, Enum.map(records, &%{"id" => &1.id, "type" => type})}
      end)

    CMS.create_post!(
      %{title: "Host", slug: "ril-#{uniq()}", custom_fields: custom_fields},
      actor: admin
    )
  end

  defp page!(admin),
    do: CMS.create_page!(%{title: "Child #{uniq()}", slug: "ril-#{uniq()}"}, actor: admin)

  defp open_editor(conn, user, post) do
    {:ok, lv, _html} = conn |> log_in(user) |> live(~p"/editor/content/post/#{post.id}")
    lv
  end

  defp card(field, record), do: "#cf-ref-#{field}-#{record.id}-inline"

  defp open_card(lv, field, record),
    do: lv |> element("#{card(field, record)}-toggle") |> render_click()

  defp edit_title(lv, field, record, title) do
    lv
    |> element("#{card(field, record)}-title")
    |> render_change(%{"_kiln_inline" => %{field => %{record.id => %{"title" => title}}}})
  end

  # The broadcast reaches the editor, which hands it to the card with
  # `send_update/2`: a message the editor sends itself, so it queues behind
  # the first render. The second render is served after it.
  defp settle(lv) do
    render(lv)
    render(lv)
  end

  defp reload(page), do: CMS.get_page!(page.id, authorize?: false, tenant: page.org_id)

  defp trash!(page, admin), do: CMS.destroy_page!(reload(page), actor: admin)

  defp trash_unannounced!(page),
    do: Ash.Seed.update!(reload(page), %{archived_at: DateTime.utc_now()})

  defp in_trash(page) do
    [trashed] = CMS.list_trashed_pages!(authorize?: false, query: [filter: [id: page.id]])
    trashed
  end

  defp subscribers(kind, id),
    do: Registry.lookup(KilnCMS.PubSub, Collab.topic(kind, id))

  defp watched(lv), do: :sys.get_state(lv.pid).socket.assigns.inline_watch

  setup do
    %{admin: authed_user(:admin)}
  end

  describe "the record is trashed elsewhere" do
    test "an open card goes gone with no client event, and nothing is written", ctx do
      field!(ctx.admin, "ril_trash")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_trash", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_trash", page)
      edit_title(lv, "ril_trash", page, "Typed before the trash")

      trash!(page, ctx.admin)
      settle(lv)

      assert has_element?(lv, ~s(#{card("ril_trash", page)}-gone[role="alert"]), @gone)
      assert has_element?(lv, "#{card("ril_trash", page)}-chip", "Moved to the trash or deleted")
      # No Save to press, and what was typed is still there to copy.
      refute has_element?(lv, "#{card("ril_trash", page)}-save")
      refute has_element?(lv, "#{card("ril_trash", page)}-title")
      assert has_element?(lv, "#{card("ril_trash", page)}-card", "Typed before the trash")
      assert in_trash(page).title == page.title

      # Nothing unsaved holds the row: the card closes, and the parent's own
      # editor is not in a conflict.
      refute open_card(lv, "ril_trash", page) =~ "data-inline-card"
      refute has_element?(lv, "#edit-conflict")
    end

    test "a purge of a record trashed unannounced makes the card gone", ctx do
      field!(ctx.admin, "ril_purge")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_purge", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_purge", page)
      # The new watch's one-off cue has been answered before the trash.
      settle(lv)

      trash_unannounced!(page)
      settle(lv)
      refute has_element?(lv, "#{card("ril_purge", page)}-gone")

      :ok = CMS.purge_page(in_trash(page), actor: ctx.admin)
      settle(lv)

      assert has_element?(lv, "#{card("ril_purge", page)}-gone", @gone)
    end

    test "a lifecycle message whose re-read still finds the record changes nothing", ctx do
      field!(ctx.admin, "ril_cue")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_cue", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_cue", page)

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        Collab.topic("page", page.id),
        {:content_lifecycle, :trashed, page.id}
      )

      settle(lv)

      refute has_element?(lv, "#{card("ril_cue", page)}-gone")
      assert has_element?(lv, "#{card("ril_cue", page)}-save")
    end

    # A trash that commits after the card's read but before the editor
    # subscribes broadcasts to nobody here, so a new watch asks the card to
    # look once. Stood in for by a watch arriving for a record already
    # trashed unannounced: the editor forgets the watch, then hears it again.
    test "a watch on a record already in the trash marks the card gone", ctx do
      field!(ctx.admin, "ril_late")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_late", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_late", page)
      render(lv)
      [{card_id, %{picker: picker_id}}] = Map.to_list(watched(lv))

      :sys.replace_state(lv.pid, fn state ->
        update_in(state, [Access.key(:socket), Access.key(:assigns), :inline_watch], fn _ ->
          %{}
        end)
      end)

      trash_unannounced!(page)
      settle(lv)
      refute has_element?(lv, "#{card("ril_late", page)}-gone")

      send(
        lv.pid,
        {KilnCMSWeb.ContentEditor.ReferenceInline, {:watch, picker_id, card_id, "page", page.id}}
      )

      settle(lv)

      assert has_element?(lv, "#{card("ril_late", page)}-gone", @gone)
    end

    test "a dynamic-type entry's card hears it on its type's name", ctx do
      type =
        CMS.create_type_definition!(%{name: "rilt#{uniq()}", label: "Ingredient"},
          actor: ctx.admin
        )

      field!(ctx.admin, "ril_dyn", type.name)

      entry =
        ContentTypes.create!(type.name, %{title: "Basil", slug: "ril-#{uniq()}"},
          actor: ctx.admin
        )

      post = post_with!(ctx.admin, [{"ril_dyn", [entry], type.name}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_dyn", entry)
      assert has_element?(lv, "#{card("ril_dyn", entry)}-card")

      :ok = ContentTypes.destroy(type.name, entry, actor: ctx.admin)
      settle(lv)

      assert has_element?(lv, "#{card("ril_dyn", entry)}-gone", @gone)
    end
  end

  describe "the record is restored" do
    test "a gone card becomes a reload offer, and Reload makes it editable again", ctx do
      field!(ctx.admin, "ril_back")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_back", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_back", page)
      edit_title(lv, "ril_back", page, "My words")

      trash!(page, ctx.admin)
      settle(lv)
      assert has_element?(lv, "#{card("ril_back", page)}-gone")

      CMS.restore_page!(in_trash(page), actor: ctx.admin)
      settle(lv)

      refute has_element?(lv, "#{card("ril_back", page)}-gone")
      assert has_element?(lv, ~s(#{card("ril_back", page)}-restored[role="status"]), @restored)
      assert has_element?(lv, "#{card("ril_back", page)}-chip", "Restored from the trash")
      # Still no Save until the reload, and the typed title is there to copy.
      refute has_element?(lv, "#{card("ril_back", page)}-save")
      assert has_element?(lv, "#{card("ril_back", page)}-card", "My words")

      lv |> element("#{card("ril_back", page)}-restored [data-inline-reload]") |> render_click()

      refute has_element?(lv, "#{card("ril_back", page)}-restored")
      assert has_element?(lv, ~s(#{card("ril_back", page)}-title[value="#{page.title}"]))
      assert has_element?(lv, "#{card("ril_back", page)}-save")

      edit_title(lv, "ril_back", page, "Saved after the restore")
      lv |> element("#{card("ril_back", page)}-save") |> render_click()
      assert reload(page).title == "Saved after the restore"
    end

    test "a restore of a card that never went gone changes nothing", ctx do
      field!(ctx.admin, "ril_live")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_live", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_live", page)

      Phoenix.PubSub.broadcast(
        KilnCMS.PubSub,
        Collab.topic("page", page.id),
        {:content_lifecycle, :restored, page.id}
      )

      settle(lv)

      refute has_element?(lv, "#{card("ril_live", page)}-restored")
      assert has_element?(lv, "#{card("ril_live", page)}-save")
    end
  end

  describe "the subscription" do
    test "lasts while the card is open: closing it unsubscribes, a later trash is not heard",
         ctx do
      field!(ctx.admin, "ril_close")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_close", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      assert subscribers("page", page.id) == []

      open_card(lv, "ril_close", page)
      render(lv)
      assert [{pid, _}] = subscribers("page", page.id)
      assert pid == lv.pid

      refute open_card(lv, "ril_close", page) =~ "data-inline-card"
      render(lv)
      assert subscribers("page", page.id) == []
      assert watched(lv) == %{}

      trash!(page, ctx.admin)
      settle(lv)

      assert Process.alive?(lv.pid)
      refute has_element?(lv, "#{card("ril_close", page)}-card")
      refute has_element?(lv, "#edit-conflict")
    end

    test "removing the card's row from the field unsubscribes", ctx do
      field!(ctx.admin, "ril_rm")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_rm", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_rm", page)
      render(lv)
      assert [{_pid, _}] = subscribers("page", page.id)

      lv |> element("#custom-field-ril_rm") |> render_hook("ref_remove", %{"id" => page.id})
      render(lv)

      refute has_element?(lv, "#{card("ril_rm", page)}-card")
      assert subscribers("page", page.id) == []
      assert watched(lv) == %{}
    end

    test "two cards on one record share it until the last one closes", ctx do
      field!(ctx.admin, "ril_one")
      field!(ctx.admin, "ril_two")
      page = page!(ctx.admin)

      post =
        post_with!(ctx.admin, [{"ril_one", [page], "page"}, {"ril_two", [page], "page"}])

      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_one", page)
      open_card(lv, "ril_two", page)
      render(lv)
      assert [_one] = subscribers("page", page.id)

      open_card(lv, "ril_one", page)
      render(lv)
      assert [_still] = subscribers("page", page.id)

      trash!(page, ctx.admin)
      settle(lv)

      assert has_element?(lv, "#{card("ril_two", page)}-gone")
    end

    test "the record's other collab traffic is ignored", ctx do
      field!(ctx.admin, "ril_noise")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_noise", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_noise", page)
      edit_title(lv, "ril_noise", page, "Kept")
      before = :sys.get_state(lv.pid).socket.assigns

      topic = Collab.topic("page", page.id)

      for message <- [
            {:block_op, %{op: {:remove_block, Ecto.UUID.generate()}, seq: 1, actor_id: nil}},
            {:typing, Ecto.UUID.generate(), "Someone", Ecto.UUID.generate()},
            {:block_thread_changed, nil},
            {:block_task_changed, nil}
          ] do
        Phoenix.PubSub.broadcast(KilnCMS.PubSub, topic, message)
      end

      settle(lv)

      after_noise = :sys.get_state(lv.pid).socket.assigns
      assert Process.alive?(lv.pid)
      assert after_noise.save_state == before.save_state
      assert after_noise.conflict == false
      assert after_noise.record.lock_version == before.record.lock_version
      assert has_element?(lv, ~s(#{card("ril_noise", page)}-title[value="Kept"]))
      assert has_element?(lv, "#{card("ril_noise", page)}-chip", "Unsaved changes")
    end
  end

  describe "typing on the card's record" do
    # The card's record has its own editors, and their typing indicators ride
    # its collab topic. A translation keeps the source's block ids, so one
    # reaching this editor would light up its own blocks (#3582).
    test "reaches that record's editors and not this one", ctx do
      field!(ctx.admin, "ril_typing")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_typing", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_typing", page)
      render(lv)

      # Someone other than this editor's user: a session drops its own
      # person's typing, which would pass this test for the wrong reason.
      {:ok, typist, _} =
        build_conn() |> log_in(authed_user(:admin)) |> live(~p"/editor/content/page/#{page.id}")

      {:ok, reader, _} =
        build_conn() |> log_in(ctx.admin) |> live(~p"/editor/content/page/#{page.id}")

      block_id = Ecto.UUID.generate()
      render_hook(typist, "comment_typing", %{"bid" => block_id})
      render(reader)
      settle(lv)

      # The broadcast went out: the record's other editor shows it.
      assert Map.has_key?(:sys.get_state(reader.pid).socket.assigns.typing, block_id)
      assert :sys.get_state(lv.pid).socket.assigns.typing == %{}
    end
  end

  describe "a Save of this record while a card's record goes to the trash" do
    # The race itself (the trash lands after the Save queued the card, before
    # the card's turn) can't be ordered from the test client, so the card is
    # made gone first and then asked its turn the way the cascade asks it.
    test "says the related record is gone, not to fix it below", ctx do
      field!(ctx.admin, "ril_cascade")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_cascade", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_cascade", page)
      settle(lv)
      edit_title(lv, "ril_cascade", page, "Typed in the card")
      [card_id] = Map.keys(watched(lv))

      trash!(page, ctx.admin)
      settle(lv)
      assert has_element?(lv, "#{card("ril_cascade", page)}-gone")

      ref = make_ref()

      :sys.replace_state(lv.pid, fn state ->
        update_in(state, [Access.key(:socket), Access.key(:assigns), :cascade], fn _ ->
          %{ref: ref, queue: [], saved: 0, then: {:save, %{}}, step: 1}
        end)
      end)

      Phoenix.LiveView.send_update(lv.pid, KilnCMSWeb.ContentEditor.ReferenceInline,
        id: card_id,
        cascade: ref
      )

      html = settle(lv)

      assert html =~
               "The related record “Typed in the card” was moved to the trash or deleted, so this record was not saved."
               |> Phoenix.HTML.html_escape()
               |> Phoenix.HTML.safe_to_string()

      refute html =~ "Fix it below"
      assert :sys.get_state(lv.pid).socket.assigns.cascade == nil
      assert CMS.get_post!(post.id, actor: ctx.admin).title == "Host"
    end
  end

  describe "the parent editor" do
    test "a trash of the child does not touch the parent; a trash of the parent does", ctx do
      field!(ctx.admin, "ril_parent")
      page = page!(ctx.admin)
      post = post_with!(ctx.admin, [{"ril_parent", [page], "page"}])
      lv = open_editor(build_conn(), ctx.admin, post)
      open_card(lv, "ril_parent", page)

      trash!(page, ctx.admin)
      settle(lv)

      assert has_element?(lv, "#{card("ril_parent", page)}-gone")
      refute has_element?(lv, "#edit-conflict")

      CMS.destroy_post!(CMS.get_post!(post.id, actor: ctx.admin), actor: ctx.admin)
      settle(lv)

      assert has_element?(
               lv,
               ~s(#edit-conflict[role="alert"]),
               "This content was moved to the trash or deleted"
             )
    end
  end
end
