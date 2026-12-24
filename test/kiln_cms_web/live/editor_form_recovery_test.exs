defmodule KilnCMSWeb.EditorFormRecoveryTest do
  @moduledoc """
  What the content editor does with the form LiveView replays after a
  reconnect (#3972). The process that answers has only the saved record; the
  page says which of its inputs hold something no save has
  (`KilnCMSWeb.ContentEditor.UnsavedList`).

  Here the replay is posted by hand, under the stamp of a session that is
  gone. What the browser puts into it is `e2e/tests/editor_offline_text.spec.js`.

  `async: false`: one case sets `:i18n` application env, which is VM-global.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Translations
  alias KilnCMSWeb.ContentEditor.UnsavedList

  @password "password123456"
  @lost "some could not be restored"
  @stale "while your last edit was on its way"

  defp authed_user(role \\ :editor, attrs \\ %{}) do
    email = "efr-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(attrs, %{
        email: email,
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: role
      })
    )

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

  defp slug, do: "efr-#{System.unique_integer([:positive])}"

  # With `after_page`, the stamp of the page it takes over, as after a
  # reconnect.
  defp session(conn, page, user, after_page \\ nil) do
    editor = if after_page, do: %{"editor" => %{"nonces" => [nonce(after_page)]}}, else: %{}

    {:ok, lv, _html} =
      conn
      |> recycle()
      |> put_connect_params(editor)
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(user)
      |> live(~p"/editor/content/page/#{page.id}")

    lv
  end

  defp quote_page(actor, attrs \\ %{}) do
    CMS.create_page!(
      Map.merge(
        %{title: "Alpha", slug: slug(), blocks: [%{"_type" => "quote", "text" => "Words"}]},
        attrs
      ),
      actor: actor
    )
  end

  defp saved(page, actor), do: CMS.get_page!(page.id, actor: actor)

  defp stamp(lv) do
    [stamp] =
      Regex.run(~r/name="_form_version" value="([^"]*)"/, render(lv), capture: :all_but_first)

    stamp
  end

  defp nonce(stamp), do: stamp |> String.split("-") |> hd()
  defp in_conflict(stamp), do: String.replace(stamp, ~r/[^-]*\z/, "")

  # The page of a session on `page`, now gone: the stamp and what the browser
  # posts for the first block.
  defp page_before(conn, page, user) do
    lv = session(conn, page, user)
    stamp = stamp(lv)
    GenServer.stop(lv.pid)
    [%Ash.Union{value: %{id: id}} | _] = saved(page, user).blocks
    %{stamp: stamp, block: %{"id" => id, "text" => "Words", "citation" => ""}}
  end

  defp replay(lv, stamp, unsaved, params, extra \\ %{}) do
    list = if is_map(unsaved), do: unsaved, else: %{"names" => unsaved}

    render_hook(
      lv,
      "recover_form",
      Map.merge(
        %{
          "_form_version" => stamp,
          "_form_unsaved" => Jason.encode!(list),
          "_target" => ["body_images"],
          "form" => params
        },
        extra
      )
    )
  end

  defp autosave(lv) do
    send(lv.pid, :autosave)
    render(lv)
  end

  defp conflict?(lv), do: has_element?(lv, "#edit-conflict")
  defp value(lv, name), do: lv |> element(~s([name="#{name}"])) |> render()

  setup %{conn: conn} do
    actor = authed_user()
    page = quote_page(actor)
    before = page_before(conn, page, actor)

    %{
      actor: actor,
      page: page,
      stamp: before.stamp,
      typed: %{
        "title" => "Alpha",
        "slug" => page.slug,
        "blocks" => %{"0" => %{before.block | "citation" => "Typed"}}
      }
    }
  end

  @citation "form[blocks][0][citation]"

  describe "nobody else saved" do
    test "unsaved text goes on as if typed now", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      assert replay(lv, ctx.stamp, [@citation], ctx.typed) =~ "Unsaved changes"
      autosave(lv)

      refute conflict?(lv)
      assert [%{value: %{citation: "Typed"}}] = saved(ctx.page, ctx.actor).blocks
    end

    test "a page with nothing unsaved changes nothing", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      html = replay(lv, ctx.stamp, [], ctx.typed)
      refute html =~ "Unsaved changes"
      refute html =~ @lost
      refute value(lv, @citation) =~ "Typed"
    end

    test "a page without a list, or with something else, has unsaved what differs",
         %{conn: conn} = ctx do
      untyped = put_in(ctx.typed, ["blocks", "0", "citation"], "")

      for list <- [
            nil,
            "unknown",
            "[]",
            "3",
            ~s({"names": "form[title]"}),
            ~s({"names": [1]}),
            ~s({"names": [], "structure": [1]}),
            ~s({"names": [], "focused": {}}),
            ~s({"names": [], "texts": {"a": "b"}}),
            ~s({"names": ["#{String.duplicate("a", 8_000_001)}"]}),
            Jason.encode!(%{"names" => List.duplicate("a", 20_001)}),
            %{"names" => ["form[title]"]}
          ] do
        assert UnsavedList.parse(list) == :unknown

        lv = session(conn, ctx.page, ctx.actor)
        html = replay(lv, ctx.stamp, [], untyped, %{"_form_unsaved" => list})
        refute html =~ "Unsaved changes"
        refute html =~ ~s(id="flash-error")

        assert replay(lv, ctx.stamp, [], ctx.typed, %{"_form_unsaved" => list}) =~
                 "Unsaved changes"

        assert value(lv, @citation) =~ "Typed"
        GenServer.stop(lv.pid)
      end

      lv = session(conn, ctx.page, ctx.actor)
      render_hook(lv, "recover_form", %{"form" => "x"})
      render_hook(lv, "recover_form", %{})
      render_hook(lv, "recover_failed", %{})
      refute value(lv, @citation) =~ "Typed"
    end

    test "a page without a list keeps a child's text and its own slug", %{conn: conn} = ctx do
      child = %{"id" => Ash.UUID.generate(), "_type" => "quote", "text" => "Child"}
      blocks = [%{"_type" => "columns", "columns" => [%{"blocks" => [child]}, %{"blocks" => []}]}]
      page = quote_page(ctx.actor, %{blocks: blocks, seo_title: "Search title"})
      lv = session(conn, page, ctx.actor)
      stamp = stamp(lv)

      [_all, block, child] =
        Regex.run(~r/name="col_child\[([^\]]+)\]\[([^\]]+)\]\[text\]"/, render(lv))

      posted = %{"title" => "Alpha", "slug" => page.slug, "seo_title" => "Search title"}
      GenServer.stop(lv.pid)

      lv = session(conn, page, ctx.actor)

      same = %{
        "_form_unsaved" => "unknown",
        "col_child" => %{block => %{child => %{"text" => "Child"}}}
      }

      refute replay(lv, stamp, [], posted, same) =~ "Unsaved changes"

      typed = put_in(same, ["col_child", block, child, "text"], "Typed")
      assert replay(lv, stamp, [], Map.put(posted, "title", "Beta"), typed) =~ "Unsaved changes"
      autosave(lv)
      assert %{title: "Beta", slug: slug, blocks: [%{value: columns}]} = saved(page, ctx.actor)
      assert slug == page.slug
      assert inspect(columns) =~ "Typed"
    end

    test "only what is not the record's counts as unsaved", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      html = replay(lv, ctx.stamp, ["form[title]", "form[slug]"], %{ctx.typed | "blocks" => nil})
      refute html =~ "Unsaved changes"
      # A second editor on the page could be the one that saves.
      GenServer.stop(lv.pid)

      # On a live document a setting waits for Save, and text does not.
      admin = authed_user(:admin)
      page = CMS.publish_page!(ctx.page, %{}, actor: admin)
      %{stamp: stamp} = page_before(conn, page, admin)
      lv = session(conn, page, admin)
      replay(lv, stamp, ["form[title]", "form[slug]"], %{ctx.typed | "title" => "New"})
      autosave(lv)
      assert %{working_title: "New"} = saved(page, admin)
      refute has_element?(lv, "#page-editor[data-dirty=true]")
    end

    # The picker posts the ticked tags, and the server makes of them what to
    # attach and what to detach.
    defp tagged_page(actor, attrs \\ %{}) do
      [ticked, other] =
        for name <- ~w(ticked other),
            do: Ash.Seed.seed!(KilnCMS.CMS.Tag, %{name: name, slug: slug()}).id

      page = quote_page(actor, Map.put(attrs, :tag_ids, [ticked]))
      posted = %{"title" => page.title, "slug" => page.slug, "tag_ids" => [ticked]}
      %{page: page, posted: posted, other: other}
    end

    test "tags nobody touched are not unsaved for a page that can't say",
         %{conn: conn, actor: actor} do
      %{page: page, posted: posted} = tagged_page(actor)
      %{stamp: stamp} = page_before(conn, page, actor)
      lv = session(conn, page, actor)
      html = replay(lv, stamp, [], posted, %{"_form_unsaved" => "unknown"})
      refute html =~ "Unsaved changes"
    end

    test "text on a tagged page that the old process saved, unheard, is no conflict",
         %{conn: conn, actor: actor} do
      %{page: page, posted: posted} = tagged_page(actor)
      %{stamp: stamp} = page_before(conn, page, actor)
      CMS.update_page!(page, %{title: "Typed"}, actor: actor)
      lv = session(conn, page, actor)

      for extra <- [%{}, %{"_form_unsaved" => "unknown"}] do
        names = ["form[title]", "form[slug]"]
        html = replay(lv, stamp, names, %{posted | "title" => "Typed"}, extra)
        refute html =~ "Unsaved changes"
        refute html =~ ~s(id="flash-error")
        refute conflict?(lv)
      end
    end

    test "tags nobody touched do not wait for Save on a live document", %{conn: conn} = ctx do
      admin = authed_user(:admin)
      %{page: page, posted: posted} = tagged_page(ctx.actor)
      page = CMS.publish_page!(page, %{}, actor: admin)
      %{stamp: stamp} = page_before(conn, page, admin)
      lv = session(conn, page, admin)
      replay(lv, stamp, ["form[title]"], %{posted | "title" => "New"})
      autosave(lv)
      assert %{working_title: "New"} = saved(page, admin)
      refute has_element?(lv, "#page-editor[data-dirty=true]")
    end

    test "a change of the tags is kept, and held over a newer record",
         %{conn: conn, actor: actor} do
      %{page: page, posted: posted, other: other} = tagged_page(actor)
      name = "form[tag_ids][]"

      for {ticked, attached} <- [
            {[other], [other]},
            {posted["tag_ids"] ++ [other], posted["tag_ids"] ++ [other]},
            {[], []}
          ] do
        %{stamp: stamp} = page_before(conn, page, actor)
        lv = session(conn, page, actor)
        change = %{posted | "tag_ids" => ticked}
        assert replay(lv, stamp, [name], change) =~ "Unsaved changes"
        autosave(lv)
        tags = CMS.get_page!(page.id, actor: actor, load: [:tags]).tags
        assert Enum.sort(Enum.map(tags, & &1.id)) == Enum.sort(attached)
        GenServer.stop(lv.pid)
      end

      %{stamp: stamp} = page_before(conn, page, actor)
      CMS.update_page!(saved(page, actor), %{title: "From B"}, actor: actor)
      lv = session(conn, page, actor)
      replay(lv, stamp, [name], %{posted | "tag_ids" => [other]})
      assert conflict?(lv)
    end

    test "a new order of the related content is a change", %{conn: conn} = ctx do
      ids = for title <- ~w(One Two), do: quote_page(ctx.actor, %{title: title}).id
      page = quote_page(ctx.actor, %{related_page_ids: ids})
      %{stamp: stamp} = page_before(conn, page, ctx.actor)
      form = &%{"title" => "Alpha", "slug" => page.slug, "related_page_ids" => ["" | &1]}
      name = "form[related_page_ids][]"

      lv = session(conn, page, ctx.actor)
      refute replay(lv, stamp, [name], form.(ids)) =~ "Unsaved changes"
      assert replay(lv, stamp, [name], form.(Enum.reverse(ids))) =~ "Unsaved changes"
      autosave(lv)

      related = CMS.get_page!(page.id, actor: ctx.actor, load: [:related_pages]).related_pages
      assert Enum.map(related, & &1.id) == Enum.reverse(ids)
    end

    test "content that does not autosave waits for Save", %{conn: conn} = ctx do
      admin = authed_user(:admin)
      page = CMS.submit_page_for_review!(ctx.page, %{}, actor: admin)
      %{stamp: stamp} = page_before(conn, page, admin)
      lv = session(conn, page, admin)
      assert replay(lv, stamp, [@citation], ctx.typed) =~ "Unsaved changes"
      autosave(lv)
      assert [%{value: %{citation: nil}}] = saved(page, admin).blocks
      assert value(lv, @citation) =~ "Typed"
    end

    test "a live document saves the text and keeps the setting for Save", %{conn: conn} = ctx do
      admin = authed_user(:admin)
      page = CMS.publish_page!(ctx.page, %{}, actor: admin)
      %{stamp: stamp} = page_before(conn, page, admin)
      lv = session(conn, page, admin)
      params = %{ctx.typed | "title" => "New title", "slug" => "typed-slug"}
      replay(lv, stamp, ["form[title]", "form[slug]"], params)
      autosave(lv)

      assert %{working_title: "New title", slug: slug} = saved(page, admin)
      assert slug == page.slug
      assert value(lv, "form[slug]") =~ "typed-slug"
      assert has_element?(lv, "#page-editor[data-dirty=true]")
    end

    test "a slug follows a title typed offline, and not one typed itself",
         %{conn: conn, actor: actor} do
      page = quote_page(actor, %{slug: "alpha"})
      %{stamp: stamp, block: block} = page_before(conn, page, actor)
      params = %{"title" => "Beta gamma", "slug" => "alpha", "blocks" => %{"0" => block}}

      lv = session(conn, page, actor)
      replay(lv, stamp, ["form[title]"], params)
      assert value(lv, "form[slug]") =~ "beta-gamma"
      GenServer.stop(lv.pid)

      lv = session(conn, page, actor)
      replay(lv, stamp, ["form[title]", "form[slug]"], %{params | "slug" => "mine"})
      assert value(lv, "form[slug]") =~ ~s(value="mine")

      # It stays theirs.
      lv
      |> form("#page-editor")
      |> render_change(%{"form" => %{"title" => "Delta"}, "_target" => ["form", "title"]})

      assert value(lv, "form[slug]") =~ ~s(value="mine")
    end

    test "a change note comes back", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, ctx.stamp, [], ctx.typed, %{"_kiln_change_note" => "Why"})
      assert :sys.get_state(lv.pid).socket.assigns.change_note == "Why"
    end

    # Its words are not in the form but come from the editor itself, and the
    # HTML copy in the form can be older than what was saved.
    test "a rich-text block keeps its saved words", %{conn: conn, actor: actor} do
      page =
        quote_page(actor, %{
          blocks: [
            %{"_type" => "rich_text", "legacy_html" => "<p>Kept</p>"},
            %{"_type" => "quote", "text" => "Words"}
          ]
        })

      %{stamp: stamp} = page_before(conn, page, actor)
      [%{value: rich}, %{value: cited}] = saved(page, actor).blocks
      lv = session(conn, page, actor)

      replay(lv, stamp, ["form[blocks][1][citation]"], %{
        "title" => "Alpha",
        "blocks" => %{
          "0" => %{"id" => rich.id, "legacy_html" => ""},
          "1" => %{"id" => cited.id, "text" => "Words", "citation" => "Typed"}
        }
      })

      autosave(lv)
      assert [%{value: after_save}, %{value: %{citation: "Typed"}}] = saved(page, actor).blocks
      assert after_save.body == rich.body
      assert after_save.legacy_html == rich.legacy_html
    end
  end

  describe "the record was saved in between" do
    setup ctx do
      CMS.update_page!(ctx.page, %{title: "From B"}, actor: ctx.actor)
      :ok
    end

    test "unsaved text is held in conflict, and saves nothing", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
      replay(lv, ctx.stamp, [@citation], ctx.typed)
      assert conflict?(lv)
      assert value(lv, @citation) =~ "Typed"
      autosave(lv)
      assert %{title: "From B", blocks: [%{value: %{citation: nil}}]} = saved(ctx.page, ctx.actor)

      # LiveView can hold the new stamp back while the person types on.
      html =
        render_change(form(lv, "#page-editor"), %{
          "_form_version" => ctx.stamp,
          "_target" => ["form", "blocks", "0", "citation"],
          "form" => put_in(ctx.typed, ["blocks", "0", "citation"], "Typed on")
        })

      refute html =~ @stale
      assert value(lv, @citation) =~ "Typed on"
      autosave(lv)
      assert %{title: "From B"} = saved(ctx.page, ctx.actor)

      # Nor any other page's.
      other = String.replace(ctx.stamp, nonce(ctx.stamp), "0123456789abcdef")

      assert render_change(form(lv, "#page-editor"), %{
               "_form_version" => other,
               "_target" => ["form", "title"],
               "form" => %{"title" => "Another"}
             }) =~ @stale

      render_click(lv, "reload_conflict", %{})
      refute conflict?(lv)
      assert value(lv, "form[title]") =~ "From B"
    end

    test "a page with nothing unsaved shows the new record", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, ctx.stamp, [], ctx.typed)
      refute conflict?(lv)
      assert value(lv, "form[title]") =~ "From B"
    end

    test "the field that has focus is left to the browser", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, ctx.stamp, %{"names" => [@citation], "focused" => @citation}, ctx.typed)
      refute conflict?(lv)
      assert value(lv, "form[title]") =~ "From B"
    end

    test "a page that can't say is held, unless it is as saved", %{conn: conn} = ctx do
      unknown = %{"_form_unsaved" => "unknown"}
      lv = session(conn, ctx.page, ctx.actor)
      same = %{"title" => "From B", "slug" => ctx.page.slug}
      refute replay(lv, ctx.stamp, [], same, unknown) =~ ~s(id="flash-error")
      refute conflict?(lv)

      replay(lv, ctx.stamp, [], ctx.typed, unknown)
      assert conflict?(lv)
      assert value(lv, @citation) =~ "Typed"
      autosave(lv)
      assert %{title: "From B"} = saved(ctx.page, ctx.actor)
    end

    test "text the save has already is no conflict", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, ctx.stamp, ["form[title]"], %{"title" => "From B", "slug" => ctx.page.slug})
      refute conflict?(lv)
      refute has_element?(lv, "#page-editor[data-dirty=true]")
    end
  end

  test "text the old process saved is no conflict, blocks included", %{conn: conn} = ctx do
    [block] = ctx.page.blocks

    CMS.update_page!(
      ctx.page,
      %{
        blocks: [
          %{
            "_type" => "quote",
            "_id" => block.value.id,
            "text" => "Words",
            "citation" => "Typed"
          }
        ]
      },
      actor: ctx.actor
    )

    [%{value: %{id: id}}] = saved(ctx.page, ctx.actor).blocks
    assert id == block.value.id

    lv = session(conn, ctx.page, ctx.actor)
    replay(lv, ctx.stamp, [@citation], ctx.typed)
    refute conflict?(lv)
    refute has_element?(lv, "#page-editor[data-dirty=true]")
  end

  # Its form can be built from the very content the next process has.
  test "a page in conflict stays in it", %{conn: conn} = ctx do
    lv = session(conn, ctx.page, ctx.actor)
    replay(lv, in_conflict(ctx.stamp), [@citation], ctx.typed)
    assert conflict?(lv)
    assert value(lv, @citation) =~ "Typed"

    lv = session(conn, ctx.page, ctx.actor)
    replay(lv, in_conflict(ctx.stamp), [], ctx.typed)
    refute conflict?(lv)
  end

  describe "a save by the page's old process" do
    defp own_save(ctx, attrs), do: CMS.update_page!(ctx.page, attrs, actor: ctx.actor)

    test "after the replay is this session's own", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
      replay(lv, ctx.stamp, [@citation], %{ctx.typed | "title" => "Alpha"})
      own_save(ctx, %{seo_title: "Its own"})
      send(lv.pid, {:record_saved, {self(), nonce(ctx.stamp)}})
      render(lv)
      refute conflict?(lv)
      assert value(lv, @citation) =~ "Typed"
      autosave(lv)
      refute conflict?(lv)

      assert %{seo_title: "Its own", blocks: [%{value: %{citation: "Typed"}}]} =
               saved(ctx.page, ctx.actor)
    end

    test "before the replay is too", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
      own_save(ctx, %{seo_title: "Its own"})
      send(lv.pid, {:record_saved, {self(), nonce(ctx.stamp)}})
      render(lv)
      replay(lv, ctx.stamp, [@citation], ctx.typed)
      refute conflict?(lv)
      autosave(lv)
      assert [%{value: %{citation: "Typed"}}] = saved(ctx.page, ctx.actor).blocks
    end

    test "is a conflict when someone else's came with it", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
      replay(lv, ctx.stamp, [@citation], ctx.typed)
      saved = own_save(ctx, %{seo_title: "Its own"})
      CMS.update_page!(saved, %{title: "From B"}, actor: ctx.actor)
      send(lv.pid, {:record_saved, {self(), nonce(ctx.stamp)}})
      render(lv)
      assert conflict?(lv)
    end

    test "is not mistaken for a co-editor's, whichever way it is told", %{conn: conn} = ctx do
      for from <- [self(), {self(), "0123456789abcdef"}, {self(), nil}] do
        lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
        before = stamp(lv)
        replay(lv, before, [@citation], ctx.typed)
        page = saved(ctx.page, ctx.actor)

        CMS.update_page!(page, %{seo_title: "B #{System.unique_integer()}"}, actor: ctx.actor)
        send(lv.pid, {:record_saved, from})
        render(lv)
        assert conflict?(lv)
        GenServer.stop(lv.pid)
      end
    end

    test "a co-editor's before the replay is a conflict", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, ctx.stamp)
      own_save(ctx, %{title: "From B"})
      send(lv.pid, {:record_saved, {self(), "0123456789abcdef"}})
      assert render(lv) =~ "From B"
      replay(lv, ctx.stamp, [@citation], ctx.typed)
      assert conflict?(lv)
    end
  end

  # The old process lives until the server notices that its line dropped, and
  # holds the lock of the field the person is in (#3978).
  describe "the field lock of the page's old process" do
    alias KilnCMS.Collab.FieldLock

    @title ~s(input[name="form[title]"])

    setup %{conn: conn} = ctx do
      topic = KilnCMSWeb.Presence.topic("page", ctx.page.id)
      old = session(conn, ctx.page, ctx.actor)
      old |> element(@title) |> render_focus()
      assert FieldLock.holder(topic, "title").pid == old.pid
      %{old: old, topic: topic}
    end

    defp readonly?(lv), do: has_element?(lv, @title <> "[readonly]")

    test "is not in the page's way, and goes to it with the focus", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, stamp(ctx.old))
      refute readonly?(lv)
      refute render(lv) =~ "is editing"

      render_hook(lv, "field_focus", %{"field" => "title"})
      assert FieldLock.holder(ctx.topic, "title").pid == lv.pid

      # What was still on its way to the old one.
      render_hook(ctx.old, "field_focus", %{"field" => "title"})
      render_hook(ctx.old, "validate", %{"form" => %{"title" => "Alpha"}})
      ctx.old |> element(@title) |> render_blur()
      GenServer.stop(ctx.old.pid)
      assert FieldLock.holder(ctx.topic, "title").pid == lv.pid
      refute readonly?(lv)
    end

    test "is not in the page's way once that process has ended either", %{conn: conn} = ctx do
      stamp = stamp(ctx.old)
      GenServer.stop(ctx.old.pid)
      lv = session(conn, ctx.page, ctx.actor, stamp)
      refute readonly?(lv)

      render_hook(lv, "field_focus", %{"field" => "title"})
      assert FieldLock.holder(ctx.topic, "title").pid == lv.pid
    end

    test "still keeps the person's second tab out", %{conn: conn} = ctx do
      # One that dropped and came back itself, too.
      for before <- [nil, "0123456789abcdef-0-"] do
        tab = session(conn, ctx.page, ctx.actor, before)
        assert readonly?(tab)
        render_hook(tab, "field_focus", %{"field" => "title"})
        assert FieldLock.holder(ctx.topic, "title").pid == ctx.old.pid
        assert readonly?(tab)
      end
    end

    test "is no other person's, whatever their page says", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, authed_user(), stamp(ctx.old))
      assert readonly?(lv)
      render_hook(lv, "field_focus", %{"field" => "title"})
      assert FieldLock.holder(ctx.topic, "title").pid == ctx.old.pid
    end

    # The stamp of a held replay counts for the form alone.
    test "is not to be had with a replay's stamp", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, in_conflict(stamp(ctx.old)), [@citation], ctx.typed)
      assert conflict?(lv)
      render_hook(lv, "field_focus", %{"field" => "title"})
      assert FieldLock.holder(ctx.topic, "title").pid == ctx.old.pid
    end

    test "is freed when the person is in another field by then, or in none",
         %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor, stamp(ctx.old))
      render_hook(lv, "field_focus", %{"field" => "excerpt"})
      assert [{"excerpt", %{pid: pid}}] = ctx.topic |> FieldLock.locks() |> Map.to_list()
      assert pid == lv.pid

      last = session(conn, ctx.page, ctx.actor, stamp(lv))
      render_hook(last, "field_blur", %{})
      assert FieldLock.locks(ctx.topic) == %{}
    end

    # The old process is saving for the taker, who has the field next.
    test "is shown as held while a takeover waits on it", %{conn: conn} = ctx do
      stamp = stamp(ctx.old)
      :sys.suspend(ctx.old.pid)
      taker = %{id: Ash.UUID.generate(), name: "Bob"}
      assert :pending = FieldLock.takeover(ctx.topic, "title", taker, self())

      lv = session(conn, ctx.page, ctx.actor, stamp)
      assert readonly?(lv)
      render_hook(lv, "field_focus", %{"field" => "title"})
      assert_receive {:lock_granted, _topic, "title"}, 10_000
      # The lock map goes out after that message, before this is answered.
      assert %{name: "Bob"} = FieldLock.holder(ctx.topic, "title")
      assert render(lv) =~ "Bob is editing"
      assert readonly?(lv)
      :sys.resume(ctx.old.pid)
    end

    # The idle rule let the field go, and then the line drops.
    test "is not taken by a page nobody is at, but by the next key", %{conn: conn} = ctx do
      FieldLock.release(ctx.topic, "title", ctx.old.pid)
      lv = session(conn, ctx.page, ctx.actor, stamp(ctx.old))
      render_hook(lv, "field_focus", %{"field" => "title", "_resent" => "true"})
      assert FieldLock.locks(ctx.topic) == %{}

      render_hook(lv, "validate", %{
        "_target" => ["form", "title"],
        "_form_version" => stamp(lv),
        "form" => %{"title" => "Typed"}
      })

      assert FieldLock.holder(ctx.topic, "title").pid == lv.pid
    end

    test "a late blur of another field costs nothing", ctx do
      ctx.old |> element(~s(textarea[name="form[blocks][0][text]"])) |> render_blur()
      assert FieldLock.holder(ctx.topic, "title").pid == ctx.old.pid
    end
  end

  describe "what can't come back is said" do
    test "blocks added, removed or moved", %{conn: conn} = ctx do
      for structure <- [[], [Ash.UUID.generate()]] do
        lv = session(conn, ctx.page, ctx.actor)

        assert replay(lv, ctx.stamp, %{"names" => [], "structure" => structure}, ctx.typed) =~
                 @lost

        GenServer.stop(lv.pid)
      end

      id = ctx.typed["blocks"]["0"]["id"]
      lv = session(conn, ctx.page, ctx.actor)
      refute replay(lv, ctx.stamp, %{"names" => [], "structure" => [id]}, ctx.typed) =~ @lost
    end

    test "a half-written comment, and a replay that was never answered", %{conn: conn} = ctx do
      for name <- ~w(comment_body assist_instruction new_category_name
                    task_assignee_id task_due_on task_note task_auto_complete
                    release_target release_action) do
        lv = session(conn, ctx.page, ctx.actor)
        assert replay(lv, ctx.stamp, [name], ctx.typed) =~ @lost
      end

      lv = session(conn, ctx.page, ctx.actor)
      assert has_element?(lv, "#form-unsaved[data-replayed=false]")
      assert render_hook(lv, "recover_failed", %{}) =~ @lost
      replay(lv, ctx.stamp, [], ctx.typed)
      assert has_element?(lv, "#form-unsaved[data-replayed=true]")
    end

    test "a related record's card", %{conn: conn} = ctx do
      for name <- ["_kiln_inline[author][x][title]", "_kiln_ref_new[author][title]"] do
        lv = session(conn, ctx.page, ctx.actor)
        assert replay(lv, ctx.stamp, [name], ctx.typed) =~ @lost
        refute has_element?(lv, "#page-editor[data-dirty=true]")
        GenServer.stop(lv.pid)
      end
    end

    test "a field of a block a co-editor removed", %{conn: conn} = ctx do
      CMS.update_page!(ctx.page, %{blocks: []}, actor: ctx.actor)
      lv = session(conn, ctx.page, ctx.actor)
      assert replay(lv, ctx.stamp, [@citation], ctx.typed) =~ @lost
      assert saved(ctx.page, ctx.actor).blocks == []
    end
  end

  describe "a column's child" do
    setup do
      previous = Application.get_env(:kiln_cms, :i18n)

      on_exit(fn ->
        Application.put_env(:kiln_cms, :i18n, previous)
        KilnCMS.Cache.bust_locale_fallbacks(KilnCMS.Accounts.default_org_id())
      end)

      child = Ash.UUID.generate()

      %{
        i18n: previous,
        child: child,
        columns: [
          %{
            "_type" => "columns",
            "columns" => [
              %{
                "blocks" => [
                  %{
                    "_type" => "image",
                    "id" => child,
                    "url" => "https://example.com/en.png",
                    "alt" => "Shoe"
                  }
                ]
              }
            ]
          }
        ]
      }
    end

    defp child_values(block, child, values),
      do: %{"col_child" => %{block => %{child => values}}}

    test "takes what was unsaved, and only that", %{conn: conn, actor: actor} = ctx do
      page = quote_page(actor, %{blocks: ctx.columns})
      %{stamp: stamp, block: %{"id" => id}} = page_before(conn, page, actor)
      lv = session(conn, page, actor)

      replay(
        lv,
        stamp,
        ["col_child[#{id}][#{ctx.child}][alt]", "col_child[#{id}][nobody][alt]"],
        %{"title" => "Alpha", "blocks" => %{"0" => %{"id" => id}}},
        child_values(id, ctx.child, %{"alt" => "Boot", "url" => "https://example.com/old.png"})
      )

      assert render(lv) =~ @lost
      autosave(lv)

      assert [%{value: %{columns: [%{"blocks" => [child]}]}}] = saved(page, actor).blocks
      assert %{"alt" => "Boot", "url" => "https://example.com/en.png"} = child
    end

    test "keeps a field shared across locales", %{conn: conn} = ctx do
      admin = authed_user(:admin)
      page = quote_page(admin, %{blocks: ctx.columns, locale: "en"})
      en = CMS.publish_page!(page, %{}, actor: admin)
      fr = Translations.create_translation!(:page, en, "fr", actor: admin)

      Application.put_env(
        :kiln_cms,
        :i18n,
        Keyword.put(ctx.i18n, :block_fields, %{"image" => [shared: [:url]]})
      )

      %{stamp: stamp, block: %{"id" => id}} = page_before(conn, fr, admin)
      lv = session(conn, fr, admin)

      [%{value: %{columns: [%{"blocks" => [%{"id" => child}]}]}}] = saved(fr, admin).blocks

      html =
        replay(
          lv,
          stamp,
          ["col_child[#{id}][#{child}][url]"],
          %{"title" => "Alpha", "blocks" => %{"0" => %{"id" => id}}},
          child_values(id, child, %{"url" => "https://evil.example/x.png"})
        )

      refute html =~ "evil.example"
    end
  end

  test "a field the editor may not write is refused when it saves", %{conn: conn} = ctx do
    granted = authed_user(:editor, %{field_grants: %{"page" => ["title"]}})
    lv = session(conn, ctx.page, granted)
    replay(lv, ctx.stamp, [@citation], ctx.typed)
    autosave(lv)
    assert [%{value: %{citation: nil}}] = saved(ctx.page, ctx.actor).blocks
  end

  describe "a rich-text block" do
    setup %{actor: actor} do
      page =
        quote_page(actor, %{blocks: [%{"_type" => "rich_text", "legacy_html" => "<p>Saved</p>"}]})

      %{page: page}
    end

    defp push_words(lv, stamp, version, event \\ "rich_text_body") do
      [_all, id] = Regex.run(~r/id="rt-(.{36})-v/, render(lv))

      render_hook(lv, event, %{
        "id" => id,
        "version" => version,
        "_form_version" => stamp,
        "doc" => %{
          "type" => "doc",
          "content" => [
            %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => "Typed"}]}
          ]
        }
      })
    end

    defp words(page, actor) do
      [%{value: block}] = saved(page, actor).blocks
      inspect(block.body) <> to_string(block.legacy_html)
    end

    defp resumed(conn, page, user, editor) do
      {:ok, lv, _html} =
        conn
        |> recycle()
        |> put_connect_params(%{"editor" => editor})
        |> Phoenix.ConnTest.init_test_session(%{})
        |> AshAuthentication.Plug.Helpers.store_in_session(user)
        |> live(~p"/editor/content/page/#{page.id}")

      lv
    end

    test "keeps its element, and a date its own, across a reconnect", %{conn: conn} = ctx do
      editor = %{
        "nonces" => ["0123456789abcdef", 3],
        "editor" => 3,
        "markdown" => 2,
        "dates" => %{"unpublish_at" => 4, "other" => 5}
      }

      html = conn |> resumed(ctx.page, ctx.actor, editor) |> render()
      assert html =~ ~r/id="rt-.{36}-v3-m2"/
      assert html =~ ~s(data-editor-version="3")

      %{dates_version: dates} =
        :sys.get_state(resumed(conn, ctx.page, ctx.actor, editor).pid).socket.assigns

      assert dates == %{scheduled_at: 0, proposed_publish_at: 0, unpublish_at: 4}
    end

    test "is on the inspector panel the page had open", %{conn: conn} = ctx do
      for {tab, open} <- [
            {"settings", :settings},
            {"history", :history},
            {"x", :preview},
            {3, :preview}
          ] do
        lv = resumed(conn, ctx.page, ctx.actor, %{"nonces" => ["x"], "tab" => tab})
        assert :sys.get_state(lv.pid).socket.assigns.inspector_tab == open
      end
    end

    test "is not taken in by made-up counts", %{conn: conn} = ctx do
      for bad <- [-1, 1_000_001, "3", 1.5, nil, %{"a" => 1}, "\"><script>"] do
        editor = %{"nonces" => ["x"], "editor" => bad, "markdown" => bad, "dates" => bad}
        assert conn |> resumed(ctx.page, ctx.actor, editor) |> render() =~ ~r/id="rt-.{36}-v0-m0"/
      end

      for bad <- ["x", nil, %{}, %{"nonces" => 3, "editor" => 3}, %{"nonces" => []}] do
        assert conn |> resumed(ctx.page, ctx.actor, bad) |> render() =~ ~r/id="rt-.{36}-v0-m0"/
      end
    end

    test "typed on the page of the process before is saved when nobody else did",
         %{conn: conn} = ctx do
      stamp = ctx.page |> then(&session(conn, &1, ctx.actor)) |> stamp()
      lv = session(conn, ctx.page, ctx.actor, stamp)
      refute push_words(lv, stamp, "0") =~ @stale
      autosave(lv)
      assert words(ctx.page, ctx.actor) =~ "Typed"
    end

    test "typed there is not put over someone else's save", %{conn: conn} = ctx do
      stamp = ctx.page |> then(&session(conn, &1, ctx.actor)) |> stamp()
      CMS.update_page!(ctx.page, %{title: "From B"}, actor: ctx.actor)
      lv = session(conn, ctx.page, ctx.actor, stamp)

      refute push_words(lv, stamp, "0", "rich_text_mirror") =~ @stale
      assert push_words(lv, stamp, "0") =~ @stale
      autosave(lv)
      refute words(ctx.page, ctx.actor) =~ "Typed"

      # In conflict the form takes it, and still nothing is saved.
      replay(lv, stamp, ["form[title]"], %{"title" => "Mine"})
      assert conflict?(lv)
      push_words(lv, stamp, "0")
      push_words(lv, stamp(lv), "0")
      assert :sys.get_state(lv.pid).socket.assigns.rich_bodies |> inspect() =~ "Typed"
      autosave(lv)
      refute words(ctx.page, ctx.actor) =~ "Typed"
    end

    defp doc(words),
      do: %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => words}]}
        ]
      }

    test "comes back with the replay", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      stamp = stamp(lv)
      [_all, id] = Regex.run(~r/id="rt-(.{36})-v/, render(lv))
      GenServer.stop(lv.pid)
      texts = &%{"names" => [], "texts" => %{id => doc(&1)}}
      form = %{"title" => "Alpha", "slug" => ctx.page.slug}

      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, stamp, texts.("Typed"), form)
      autosave(lv)
      assert words(ctx.page, ctx.actor) =~ "Typed"
      refute has_element?(lv, "#page-editor[data-dirty=true]")

      # The page sends it once more, which changes nothing.
      render_hook(lv, "rich_text_body", %{
        "id" => id,
        "version" => "0",
        "_form_version" => stamp(lv),
        "_resent" => "true",
        "doc" => doc("Typed")
      })

      refute has_element?(lv, "#page-editor[data-dirty=true]")

      # Saved by the old process, unheard: no conflict. Anything else is one.
      GenServer.stop(lv.pid)
      lv = session(conn, ctx.page, ctx.actor)
      replay(lv, stamp, texts.("Typed"), form)
      refute conflict?(lv)
      replay(lv, stamp, texts.("Mine"), form)
      assert conflict?(lv)
      assert render(lv) =~ "Mine"
      autosave(lv)
      refute words(ctx.page, ctx.actor) =~ "Mine"
    end

    test "says whether a push was taken", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      [_all, id] = Regex.run(~r/id="rt-(.{36})-v/, render(lv))
      push = %{"id" => id, "version" => "0", "_form_version" => stamp(lv), "doc" => doc("Typed")}

      render_hook(lv, "rich_text_body", push)
      assert_reply(lv, %{taken: true})
      render_hook(lv, "rich_text_mirror", push)
      assert_reply(lv, %{taken: true})

      for event <- ~w(rich_text_body rich_text_mirror) do
        render_hook(lv, event, %{push | "version" => "9"})
        assert_reply(lv, %{taken: false})
      end
    end

    test "is mentioned when its block is gone", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      list = %{"names" => [], "texts" => %{Ash.UUID.generate() => doc("Typed")}}
      assert replay(lv, stamp(lv), list, %{"title" => "Alpha", "slug" => ctx.page.slug}) =~ @lost
    end

    test "is not taken from a page that knows of a conflict first", %{conn: conn} = ctx do
      lv = session(conn, ctx.page, ctx.actor)
      assert push_words(lv, in_conflict(stamp(lv)), "0") =~ @stale
      assert push_words(lv, %{"a" => 1}, "0") =~ @stale
      autosave(lv)
      refute words(ctx.page, ctx.actor) =~ "Typed"

      # Its own page as it is, and one from before the stamp.
      push_words(lv, stamp(lv), "0")
      autosave(lv)
      assert words(ctx.page, ctx.actor) =~ "Typed"
    end
  end

  # The upload's own change event keeps its meaning.
  test "an image upload starting changes nothing", %{conn: conn} = ctx do
    lv = session(conn, ctx.page, ctx.actor)

    html =
      render_hook(lv, "validate", %{
        "_target" => ["body_images"],
        "_form_version" => ctx.stamp,
        "_form_unsaved" => ~s({"names": ["#{@citation}"]}),
        "form" => ctx.typed
      })

    refute html =~ "Unsaved changes"
    refute value(lv, @citation) =~ "Typed"
  end
end
