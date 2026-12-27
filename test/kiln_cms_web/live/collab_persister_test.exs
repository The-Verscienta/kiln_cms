defmodule KilnCMSWeb.CollabPersisterTest do
  @moduledoc """
  Under active collaboration only ONE editor persists (the lowest user id —
  the same deterministic election the advisory field locks use): concurrent
  autosaves would race the optimistic lock even though CRDT content has
  converged. The others show a "synced" indicator, and take over persistence
  if the persister leaves.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMSWeb.ContentEditor.Session
  alias KilnCMSWeb.Presence

  @password "password123456"

  # Every assertion below is downstream of collaboration being ON, and the flag
  # is `Application.get_env(:kiln_cms, :collab_prototype)` — **VM-global**, set
  # true by `config/test.exs` and re-read on every editor mount. An `async: true`
  # neighbour that flips it off turns `collab_active?/1` false here, the
  # co-editor never stands down, and the failure lands on `"Synced live"` with
  # nothing pointing at the cause.
  #
  # That is not hypothetical: it is what #1067 was filed as (a presence race,
  # 1 failure in 3 full-suite runs, never in isolation) and PR #1090 found and
  # fixed — by making `KilnCMSWeb.CollabSavedRefreshTest`, the only test that
  # turns the flag off, `async: false`. Nothing stops the next one, so this
  # check stands in front of the assertions and says which class of failure it
  # is. Cheap, and it fails on the right line.
  setup do
    assert KilnCMS.Collab.Crdt.enabled?(),
           """
           :collab_prototype is off, so every collaboration assertion in this file
           would fail for a reason that has nothing to do with what it tests.

           config/test.exs sets it true at boot, and the flag is VM-global — so a
           concurrent `async: true` test flipped it and did not put it back, or
           put it back after this one had already mounted. Find the test that
           writes `:collab_prototype` and make its module `async: false`, as
           KilnCMSWeb.CollabSavedRefreshTest and KilnCMSWeb.CollabChannelTest are
           (#1067, PR #1090).
           """

    :ok
  end

  defp authed_user(role) do
    email = "cp-#{System.unique_integer([:positive])}@example.com"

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
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp slug, do: "cp-#{System.unique_integer([:positive])}"

  # Poll a LiveView's render until `fun.(html)` holds (presence diffs arrive
  # asynchronously; never assert on a fixed sleep).
  #
  # Deadline-based (#1349). This helper's budget was already raised once
  # chasing a flake (#1095: 40 tries → 60, matching the sibling
  # `CollabSavedRefreshTest`) — the exact way a `tries` count decays that
  # ConnCase.eventually/4's docstring post-mortems. A deadline ends the
  # ratchet: generous when saturated, free when the condition already holds.
  defp await(lv, fun) do
    KilnCMS.Test.Eventually.eventually(
      fn ->
        html = render(lv)
        fun.(html) && html
      end,
      message: fn -> "condition never held; last render:\n#{render(lv)}" end
    )
  end

  defp two_editors do
    a = authed_user(:editor)
    b = authed_user(:editor)
    low = Enum.min_by([a, b], & &1.id)
    high = Enum.max_by([a, b], & &1.id)
    {low, high}
  end

  test "only the elected persister autosaves; the co-editor shows synced", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Original", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")

    # Both sessions see each other before we assert election behavior.
    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    # The persister's autosave works as always. Done FIRST and confirmed
    # landed (#1095): a negative assertion that only checks "still Original"
    # passes for the wrong reason if it merely hasn't happened *yet*, and
    # can't tell "correctly refused to write" apart from "hasn't tried". A
    # confirmed prior write it must NOT clobber is a stronger anchor than the
    # seed value, and rules out both sessions silently failing to save at all.
    lv_low |> form("#page-editor", form: %{title: "From low"}) |> render_change()
    send(lv_low.pid, :autosave)
    await(lv_low, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: low).title == "From low"

    # The non-persister's edit does NOT autosave — indicator says synced, and
    # the persister's write above survives untouched.
    #
    # `await/2`, not a bare `render/1`. Presence is eventually consistent: the
    # `await` above proves two editors were present at *some* instant, and
    # nothing holds them there across the edit. Sampling one render makes a diff
    # in flight decide the test; polling tolerates it and still fails, with the
    # same message, when the co-editor genuinely autosaved.
    lv_high |> form("#page-editor", form: %{title: "From high"}) |> render_change()
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Synced live"))
    assert CMS.get_page!(page.id, actor: low).title == "From low"
  end

  # #2772: a tab whose rich-text blocks couldn't join the room edits in
  # single-user editors, so its text is in its own form and not in the room.
  # Standing down for the persister would show "Synced live" over text that
  # nobody ever saves.
  test "a co-editor whose blocks fell back to single-user saves its own edits", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Fallback", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    render_hook(lv_high, "collab_unavailable", %{})

    lv_high |> form("#page-editor", form: %{title: "Typed alone"}) |> render_change()
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: high).title == "Typed alone"
  end

  # #3941: a tab the admin allowlist refuses leaves the room and saves its own
  # text. When the persister saved since, that text is held, and the page must
  # be able to tell (`assets/js/collab_refusal.js` reads both attributes).
  test "a co-editor that leaves the room after the persister saved is held, and says so", %{
    conn: conn
  } do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Original", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    lv_high |> form("#page-editor", form: %{title: "From high"}) |> render_change()
    await(lv_high, &(&1 =~ "Synced live"))
    assert has_element?(lv_high, ~s(#page-editor[data-conflict="false"]))

    lv_low |> form("#page-editor", form: %{title: "From low"}) |> render_change()
    send(lv_low.pid, :autosave)
    await(lv_low, &(&1 =~ "Saved"))

    render_hook(lv_high, "collab_unavailable", %{})
    lv_high |> form("#page-editor", form: %{title: "From high, alone"}) |> render_change()
    send(lv_high.pid, :autosave)

    await(lv_high, fn _html -> has_element?(lv_high, ~s(#page-editor[data-conflict="true"])) end)
    assert has_element?(lv_high, ~s(#page-editor[data-dirty="true"][data-synced="false"]))
    assert CMS.get_page!(page.id, actor: low).title == "From low"
  end

  # #3941: standing down cancelled the autosave of a title only this tab has.
  test "a title typed before the tab left the room is saved by it", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Original", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    lv_high |> form("#page-editor", form: %{title: "Typed in the room"}) |> render_change()
    await(lv_high, &(&1 =~ "Synced live"))
    # Nobody else saves it, so the page must not go without asking.
    assert has_element?(lv_high, ~s(#page-editor[data-dirty="true"][data-synced="false"]))

    render_hook(lv_high, "collab_unavailable", %{})
    refute render(lv_high) =~ "Synced live"
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: high).title == "Typed in the room"
  end

  # #3387: a solo tab is marked in presence and stands out of the election.
  # It used to keep counting, so with the lowest id it stayed the persister:
  # the room's peers stood down for a tab whose form holds none of the room's
  # text, and nobody saved it. It stays in the roster.
  test "a solo tab with the lowest id hands persistence to the room", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Fallback", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_low, &(&1 =~ "2 editing"))
    await(lv_high, &(&1 =~ "2 editing"))

    lv_high |> form("#page-editor", form: %{title: "Typed in the room"}) |> render_change()
    await(lv_high, &(&1 =~ "Synced live"))

    render_hook(lv_low, "collab_unavailable", %{})

    # The presence diff re-runs the election: high takes over its own text.
    await(lv_high, &(not (&1 =~ "Synced live")))
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: high).title == "Typed in the room"

    # Still in the roster, both ways.
    assert render(lv_high) =~ "2 editing"
    assert render(lv_low) =~ "2 editing"
    assert [%{solo?: true}] = Enum.filter(Presence.editors("page", page.id), &(&1.id == low.id))
  end

  # #3387: a socket rejoin is a new LiveView that tracks the tab as an
  # ordinary collab tab again. The browser re-sends `collab_unavailable` on
  # reconnect (`onReconnected` in rich_text.js), and the new process must mark
  # presence solo again: its `collab_solo?` starts false, so the idempotence
  # guard does not swallow it.
  test "a remounted solo tab is marked solo again by its second report", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Rejoin", slug: slug()}, actor: low)
    solo_low? = fn -> Enum.find(Presence.editors("page", page.id), &(&1.id == low.id)) end

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_high, &(&1 =~ "2 editing"))
    render_hook(lv_low, "collab_unavailable", %{})

    # The socket drops: the old process goes, the rejoin mounts a new one.
    GenServer.stop(lv_low.pid)
    await(lv_high, &(not (&1 =~ "2 editing")))

    {:ok, lv_rejoined, _} =
      build_conn() |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")

    await(lv_high, &(&1 =~ "2 editing"))
    assert %{solo?: false} = solo_low?.()

    render_hook(lv_rejoined, "collab_unavailable", %{})

    KilnCMS.Test.Eventually.eventually(fn -> match?(%{solo?: true}, solo_low?.()) end,
      message: fn -> "the rejoined tab was not marked solo again" end
    )

    lv_high |> form("#page-editor", form: %{title: "Saved by the room"}) |> render_change()
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: high).title == "Saved by the room"
  end

  # A user counts while ANY of their tabs is in the room: that tab holds the
  # room's text and saves it. Only when every tab is solo do they stand down.
  test "a user with one solo tab and one room tab still stands", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Two tabs", slug: slug()}, actor: low)

    {:ok, lv_solo, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, _lv_room, _} = build_conn() |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_high, &(&1 =~ "2 editing"))

    render_hook(lv_solo, "collab_unavailable", %{})

    KilnCMS.Test.Eventually.eventually(
      fn ->
        Enum.any?(Presence.list(Presence.topic("page", page.id))[low.id].metas, & &1.solo)
      end,
      message: fn -> "the solo tab was never marked in presence" end
    )

    assert [%{solo?: false}] = Enum.filter(Presence.editors("page", page.id), &(&1.id == low.id))

    lv_high |> form("#page-editor", form: %{title: "Typed by high"}) |> render_change()
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Synced live"))
    assert CMS.get_page!(page.id, actor: high).title == "Two tabs"
  end

  test "the election leaves solo users out, and an all-solo roster elects anyone" do
    me = %{id: "b"}
    solo_low = %{id: "a", solo?: true}
    room_me = %{id: "b", solo?: false}
    room_high = %{id: "c", solo?: false}

    assert Session.persister?(me, [solo_low, room_me, room_high])
    refute Session.persister?(%{id: "c"}, [solo_low, room_me, room_high])
    # An entry from an older node has no `solo?`: it counts, as before.
    refute Session.persister?(me, [%{id: "a"}, room_me])
    assert Session.persister?(me, [solo_low])
    assert Session.persister?(me, [])
  end

  test "a lone editor autosaves exactly as before", %{conn: conn} do
    editor = authed_user(:editor)
    page = CMS.create_page!(%{title: "Solo", slug: slug()}, actor: editor)

    {:ok, lv, _} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{page.id}")

    lv |> form("#page-editor", form: %{title: "Solo saved"}) |> render_change()
    send(lv.pid, :autosave)
    await(lv, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: editor).title == "Solo saved"
  end

  test "the co-editor takes over persistence when the persister leaves", %{conn: conn} do
    {low, high} = two_editors()
    page = CMS.create_page!(%{title: "Handoff", slug: slug()}, actor: low)

    {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")
    {:ok, lv_high, _} = build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")
    await(lv_high, &(&1 =~ "2 editing"))

    # Pending edits are only "synced" while the persister is around…
    lv_high |> form("#page-editor", form: %{title: "Now mine"}) |> render_change()
    await(lv_high, &(&1 =~ "Synced live"))

    # …but when they leave, the survivor is elected and saves them.
    GenServer.stop(lv_low.pid)
    await(lv_high, &(not (&1 =~ "2 editing")))
    send(lv_high.pid, :autosave)
    await(lv_high, &(&1 =~ "Saved"))
    assert CMS.get_page!(page.id, actor: high).title == "Now mine"
  end

  # #3462: under collaboration TipTap fires its update for other peers' text
  # too, and every tab used to push it — one keystroke became N body events,
  # and a tab nobody touched never idled out. The rich-text host now says
  # which tab persists the room, and only that tab relays remote text, as
  # `rich_text_mirror` (assets/js/rich_text_push.js).
  describe "which tab relays other peers' text (#3462)" do
    defp rich_text_page(actor) do
      CMS.create_page!(
        %{
          title: "Mirror",
          slug: slug(),
          blocks: [%{"_type" => "rich_text", "legacy_html" => ""}]
        },
        actor: actor
      )
    end

    defp persister_attr(lv) do
      [value] =
        Regex.run(~r/data-collab-persister="([^"]*)"/, render(lv), capture: :all_but_first)

      value
    end

    defp doc(text),
      do: %{
        "type" => "doc",
        "content" => [
          %{"type" => "paragraph", "content" => [%{"type" => "text", "text" => text}]}
        ]
      }

    defp body_text(page, actor) do
      [%Ash.Union{value: %{body: [%{"children" => [%{"text" => text}]}]}}] =
        CMS.get_page!(page.id, actor: actor).blocks

      text
    end

    test "the host names the persister's tab, and the election follows a leave",
         %{conn: conn} do
      {low, high} = two_editors()
      page = rich_text_page(low)

      {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")

      {:ok, lv_high, _} =
        build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")

      await(lv_high, &(&1 =~ "2 editing"))
      await(lv_low, &(&1 =~ "2 editing"))

      assert persister_attr(lv_low) == "true"
      assert persister_attr(lv_high) == "false"

      GenServer.stop(lv_low.pid)
      await(lv_high, &(&1 =~ ~s(data-collab-persister="true")))
    end

    # #3941: `data-synced` lets a refused page go without a question.
    test "only a tab holding nothing but the room's text counts as synced", %{conn: conn} do
      {low, high} = two_editors()
      page = rich_text_page(low)
      [%Ash.Union{value: block}] = page.blocks

      {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")

      {:ok, lv_high, _} =
        build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")

      await(lv_low, &(&1 =~ "2 editing"))
      await(lv_high, &(&1 =~ "2 editing"))

      push = fn text ->
        render_hook(lv_high, "rich_text_body", %{
          "id" => block.id,
          "idx" => "0",
          "doc" => doc(text)
        })
      end

      push.("in the room")
      assert has_element?(lv_high, ~s(#page-editor[data-dirty="true"][data-synced="true"]))

      lv_high |> form("#page-editor", form: %{title: "Only here"}) |> render_change()
      assert has_element?(lv_high, ~s(#page-editor[data-dirty="true"][data-synced="false"]))

      # More room text does not make the title anybody else's.
      push.("in the room, and more")
      assert has_element?(lv_high, ~s(#page-editor[data-dirty="true"][data-synced="false"]))
    end

    test "the persister's mirrored body is autosaved like its own", %{conn: conn} do
      {low, high} = two_editors()
      page = rich_text_page(low)
      [%Ash.Union{value: block}] = page.blocks

      {:ok, lv_low, _} = conn |> log_in(low) |> live(~p"/editor/content/page/#{page.id}")

      {:ok, lv_high, _} =
        build_conn() |> log_in(high) |> live(~p"/editor/content/page/#{page.id}")

      await(lv_low, &(&1 =~ "2 editing"))
      await(lv_high, &(&1 =~ "2 editing"))

      render_hook(lv_low, "rich_text_mirror", %{
        "id" => block.id,
        "idx" => "0",
        "doc" => doc("typed by the other peer")
      })

      send(lv_low.pid, :autosave)
      await(lv_low, &(&1 =~ "Saved"))
      assert body_text(page, low) == "typed by the other peer"
    end
  end
end
