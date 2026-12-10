defmodule KilnCMSWeb.PreviewLiveTest do
  @moduledoc "Multiplayer live preview with presence + cursors (#343)."
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp authed_user(name) do
    email = "prev-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      name: name,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :editor
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp conn_for(name) do
    Phoenix.ConnTest.build_conn()
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(authed_user(name))
  end

  defp a_page do
    actor =
      Ash.Seed.seed!(User, %{
        email: "prev-admin-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    CMS.create_page!(
      %{
        title: "Shared Draft",
        slug: "prev-#{System.unique_integer([:positive])}",
        blocks:
          KilnCMS.TypedFixtures.typed_blocks([
            %{type: :heading, content: "Together", data: %{"level" => 1}, order: 0}
          ])
      },
      actor: actor
    )
  end

  test "co-viewers see each other in the presence bar" do
    page = a_page()
    path = ~p"/editor/preview/page/#{page.id}"

    {:ok, alice, _} = live(conn_for("Alice"), path)
    # Alice alone: no "N viewing" count badge yet (the aria-label always says
    # "People viewing", so match the count text specifically).
    refute render(alice) =~ "2 viewing"

    # Wait on Bob's join itself, not on a window for it (#3620, as #3291
    # does for a leave): every Presence diff in the VM goes through one
    # queue, so on a loaded suite it can take longer than a polling budget.
    # The bound only matters if the join never comes.
    presence_topic = KilnCMSWeb.Presence.preview_topic("page", page.id)
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, presence_topic)

    {:ok, bob, _} = live(conn_for("Bob"), path)

    # Bob tracked himself in his connected mount, so the tracker has him now.
    [bob_key] =
      for %{key: key, name: "Bob"} <- KilnCMSWeb.Presence.preview_viewers("page", page.id),
          do: key

    assert_receive %Phoenix.Socket.Broadcast{
                     topic: ^presence_topic,
                     event: "presence_diff",
                     payload: %{joins: %{^bob_key => _}}
                   },
                   30_000

    # Bob's join reaches Alice via that diff, sent to her in the same
    # broadcast, so this poll only covers her handling it. It looks for Bob
    # where a viewer's name is drawn, not anywhere in the render (#3641).
    eventually_viewing(alice, "Bob", true)
    assert render(alice) =~ "2 viewing"

    # Bob read the roster after tracking himself, on mount: no diff involved.
    assert viewer_shown?(bob, "Alice")
  end

  test "the preview wears the delivery templates' public-* theme hooks (#1682)" do
    page = a_page()

    {:ok, lv, _} = live(conn_for("Hooks"), ~p"/editor/preview/page/#{page.id}")

    # The same hooks show*.html.heex carries, so a preset (monograph) or a
    # site's custom CSS styles the preview as it styles the live page.
    assert has_element?(
             lv,
             ".public-shell article.public-article h1.public-title",
             "Shared Draft"
           )

    assert has_element?(lv, "article.public-article > #preview-blocks.public-body")
  end

  test "a viewer's cursor moves appear on a co-viewer's screen" do
    page = a_page()
    path = ~p"/editor/preview/page/#{page.id}"

    {:ok, alice, _} = live(conn_for("Alice"), path)
    {:ok, bob, _} = live(conn_for("Bob"), path)

    # No remote cursors until someone moves.
    refute render(bob) =~ "remote-cursor"

    render_hook(alice, "cursor", %{"x" => 0.5, "y" => 0.25})

    html = render(bob)
    assert html =~ "remote-cursor"
    assert html =~ "Alice"
    assert html =~ "left:50.0%;top:25.0%"

    # Alice does not render her own cursor.
    refute render(alice) =~ "remote-cursor"
  end

  test "an edge cursor coordinate (JSON integer 0/1) does not crash the render" do
    page = a_page()
    path = ~p"/editor/preview/page/#{page.id}"

    {:ok, alice, _} = live(conn_for("Alice"), path)
    {:ok, bob, _} = live(conn_for("Bob"), path)

    # A cursor exactly at the left/top edge arrives as the integer 0 (JS 0/500);
    # float_to_binary/2 raises on an integer, so this must be handled.
    render_hook(alice, "cursor", %{"x" => 0, "y" => 1})

    html = render(bob)
    assert html =~ "remote-cursor"
    assert html =~ "left:0.0%;top:100.0%"
  end

  test "leaving drops a viewer (and their cursor) for everyone else" do
    page = a_page()
    path = ~p"/editor/preview/page/#{page.id}"

    {:ok, alice, _} = live(conn_for("Alice"), path)
    {:ok, bob, _} = live(conn_for("Bob"), path)

    render_hook(bob, "cursor", %{"x" => 0.1, "y" => 0.1})
    assert render(alice) =~ "remote-cursor"

    # Wait on Bob's leave itself, not on a window for it (#3291): every
    # Presence diff in the VM goes through one queue, so on a loaded suite the
    # diff can take longer than any render-polling budget. The bound only
    # matters if the leave never comes.
    presence_topic = KilnCMSWeb.Presence.preview_topic("page", page.id)
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, presence_topic)

    [bob_key] =
      for %{key: key, name: "Bob"} <- KilnCMSWeb.Presence.preview_viewers("page", page.id),
          do: key

    # Bob closes his window.
    ref = Process.monitor(bob.pid)
    GenServer.stop(bob.pid)
    assert_receive {:DOWN, ^ref, :process, _, _}

    assert_receive %Phoenix.Socket.Broadcast{
                     topic: ^presence_topic,
                     event: "presence_diff",
                     payload: %{leaves: %{^bob_key => _}}
                   },
                   30_000

    # Alice sees the presence drop and Bob's cursor removed (via that leave
    # diff). It was sent to her in the same broadcast, so this poll only
    # covers her handling it.
    eventually_viewing(alice, "Bob", false)
    refute has_element?(alice, ~s([data-role="remote-cursor"]))
    refute render(alice) =~ "2 viewing"
  end

  # Whether `view` draws `name` as a viewer: a presence-bar chip (its `title`)
  # or a remote cursor's label. Not a substring of the whole render (#3641):
  # the root element carries `data-phx-session` and `data-phx-static`, base64
  # of the LiveView's random id, so a short name like "Bob" turns up inside
  # them on some runs. That made "Bob" outlive Bob's leave on a view whose
  # roster and cursors had already dropped him.
  defp viewer_shown?(view, name) do
    has_element?(view, ~s([aria-label="People viewing"] [title="#{name}"])) or
      has_element?(view, ~s([data-role="remote-cursor"]), name)
  end

  defp eventually_viewing(view, name, shown?) do
    KilnCMS.Test.Eventually.eventually(fn -> viewer_shown?(view, name) == shown? end,
      timeout_ms: 5_000,
      message:
        "expected #{name} #{if shown?, do: "shown", else: "gone"} as a viewer within 5000ms"
    )
  end

  # #2767: the pop-out preview drew an empty `<p>` for a video block and for
  # a fragment, which it never expanded.
  test "the pop-out preview shows a video player and an inlined fragment" do
    clip = Ash.UUID.generate()

    shared =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Shared",
        slug: "prev-shared-#{System.unique_integer([:positive])}",
        state: :published,
        blocks: [%{"_type" => "heading", "text" => "Shared call to action"}]
      })

    draft =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Draft",
        slug: "prev-#{System.unique_integer([:positive])}",
        state: :draft,
        blocks: [
          %{"_type" => "video", "media_id" => clip},
          %{"_type" => "fragment", "ref" => %{"type" => "page", "id" => shared.id}}
        ]
      })

    {:ok, _lv, html} = live(conn_for("Alice"), ~p"/editor/preview/page/#{draft.id}")

    assert html =~ ~s(<figure class="kiln-video">)
    assert html =~ ~s(src="/media/#{clip}/stream")
    assert html =~ "Shared call to action"
  end

  # #2769: the preview rendered every heading block as an h2.
  test "the pop-out preview renders a heading at its own level" do
    draft =
      Ash.Seed.seed!(KilnCMS.CMS.Page, %{
        title: "Draft",
        slug: "prev-#{System.unique_integer([:positive])}",
        state: :draft,
        blocks: [%{"_type" => "heading", "text" => "Subsection", "level" => 3}]
      })

    {:ok, _lv, html} = live(conn_for("Alice"), ~p"/editor/preview/page/#{draft.id}")

    assert html =~ "<h3>Subsection</h3>"
  end

  describe "shared locale switcher (#378)" do
    defp with_translation(page) do
      CMS.create_page!(
        %{
          title: "Gemeinsamer Entwurf",
          slug: page.slug,
          locale: "de",
          blocks:
            KilnCMS.TypedFixtures.typed_blocks([
              %{type: :heading, content: "Zusammen", data: %{"level" => 1}, order: 0}
            ])
        },
        authorize?: false
      )
    end

    test "switching moves every co-viewer to the sibling locale" do
      page = a_page()
      de = with_translation(page)
      path = "/editor/preview/page/#{page.id}"

      {:ok, alice, _} = live(conn_for("Alice"), path)
      {:ok, bob, _} = live(conn_for("Bob"), path)

      # Bob's connected mount tracked him and then read the roster, Alice
      # already in it, so both are there without waiting on a Presence diff
      # (#3620). The switch below reaches Bob over the preview topic, which
      # he subscribed to in that same mount.
      assert render(bob) =~ "2 viewing"

      # Both see the switcher with both locales.
      assert render(alice) =~ "preview-locale-switch"
      assert render(alice) =~ "de"

      # Alice switches; Alice AND Bob are navigated to the German variant.
      render_change(alice, "switch_variant", %{"id" => de.id})
      assert_redirect(alice, "/editor/preview/page/#{de.id}")
      assert_redirect(bob, "/editor/preview/page/#{de.id}")
    end

    test "an id outside the sibling list is ignored" do
      page = a_page()
      _de = with_translation(page)
      other = a_page()

      {:ok, alice, _} = live(conn_for("Alice"), "/editor/preview/page/#{page.id}")

      render_change(alice, "switch_variant", %{"id" => other.id})
      refute_redirected(alice, "/editor/preview/page/#{other.id}")
    end

    test "a single-locale document shows a locale badge, not a switcher" do
      page = a_page()

      {:ok, alice, _} = live(conn_for("Alice"), "/editor/preview/page/#{page.id}")

      html = render(alice)
      refute html =~ "preview-locale-switch"
      assert html =~ ~s(data-role="locale")
    end
  end
end
