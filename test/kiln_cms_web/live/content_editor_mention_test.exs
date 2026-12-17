defmodule KilnCMSWeb.ContentEditorMentionTest do
  @moduledoc """
  The composer's `@` autocomplete.

  `KilnCMS.CMS.MentionsTest` proves the matching rule; this proves the editor
  is wired to it — that the dropdown opens on the handle being typed and not on
  one finished three sentences ago, that picking rewrites the draft the Send
  button will actually post, and that a comment sent this way carries a handle
  `Mentions.resolve/2` resolves.

  Every test creates its teammates **before** opening the editor: the roster is
  read once at mount, deliberately (a keystroke costs no query), so someone
  invited mid-session isn't suggestible until the editor is reloaded.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Mentions

  @password "password123456"

  defp authed_user(role, name) do
    email = "mention-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role,
      name: name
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

  defp page(actor) do
    CMS.create_page!(
      %{
        title: "Mentions spec",
        slug: "mentions-#{System.unique_integer([:positive])}",
        blocks: [%{"_type" => "quote", "text" => "First block"}]
      },
      actor: actor
    )
  end

  defp block_id(page), do: page.blocks |> hd() |> Map.fetch!(:value) |> Map.fetch!(:id)

  defp write(lv, body), do: render_change(lv, "comment_draft", %{"comment_body" => body})

  # A distinctive surname per call, so a test's own people are the only ones
  # its assertions can match.
  defp surname, do: "Q#{System.unique_integer([:positive])}"

  defp handle_for(family), do: "alice#{String.downcase(family)}"

  # Mount with the composer open on the block, after the roster exists.
  defp open_composer(conn, editor) do
    target = page(editor)
    {:ok, lv, _html} = conn |> log_in(editor) |> live(~p"/editor/content/page/#{target.id}")
    render_click(lv, "comment_open", %{"bid" => block_id(target)})
    {lv, target}
  end

  setup do
    %{editor: authed_user(:editor, "Opener #{surname()}")}
  end

  describe "the dropdown" do
    setup do
      family = surname()
      %{family: family, alice: authed_user(:editor, "Alice #{family}")}
    end

    # The shortest handle that names her alone — she is the only Alice here, so
    # `@alice` is offered rather than the full `@alice<surname>`. The longer
    # form is what ambiguity forces, not the default.
    test "suggests a teammate once an @ is being typed, under the shortest handle", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      html = write(lv, "Can you look at this @alice")

      assert html =~ "Alice #{ctx.family}"
      assert html =~ "@alice<"
      refute html =~ "@#{handle_for(ctx.family)}"
    end

    test "a bare @ offers the roster — pressing @ is a request to see who's here", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      assert write(lv, "@") =~ "Alice #{ctx.family}"
    end

    test "matches case-insensitively and through the separators a name might use", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)

      for typed <- ["@ALICE", "@Alice-#{ctx.family}", "@alice_#{String.downcase(ctx.family)}"] do
        assert write(lv, "Hey #{typed}") =~ "Alice #{ctx.family}"
      end
    end

    test "stays closed when there is no @ being typed", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      refute write(lv, "Just plain prose about alice") =~ "Alice #{ctx.family}"
    end

    # The dropdown follows the handle under the cursor, not every handle in the
    # body — reopening over a mention finished three sentences ago would fight
    # the person typing.
    test "closes once the author moves past the mention", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)

      assert write(lv, "@alice") =~ "Alice #{ctx.family}"

      refute write(lv, "@#{handle_for(ctx.family)} please check this") =~ "Alice #{ctx.family}"
    end

    test "an email address in the body does not open it", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      refute write(lv, "mail alice@#{String.downcase(ctx.family)}") =~ "Alice #{ctx.family}"
    end

    test "closes when the panel does", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)

      assert write(lv, "@alice") =~ "Alice #{ctx.family}"
      refute render_click(lv, "comment_close", %{}) =~ "Alice #{ctx.family}"
    end
  end

  describe "ambiguity" do
    setup do
      one = surname()
      two = surname()

      %{
        one: one,
        two: two,
        alice_one: authed_user(:editor, "Alice #{one}"),
        alice_two: authed_user(:editor, "Alice #{two}")
      }
    end

    test "two Alices are both offered, each under a handle that resolves", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      html = write(lv, "@alice")

      assert html =~ "Alice #{ctx.one}"
      assert html =~ "Alice #{ctx.two}"
      assert html =~ "@#{handle_for(ctx.one)}"

      # And the offer is honest: that handle names exactly that person.
      assert [%{id: id}] =
               Mentions.resolve("@#{handle_for(ctx.one)}", [ctx.alice_one, ctx.alice_two])

      assert id == ctx.alice_one.id
    end

    # `@alice` is what was typed and what neither Alice can be reached by;
    # offering it would be offering a mention that notifies nobody.
    test "the bare ambiguous handle is never the one offered", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      html = write(lv, "@alice")

      assert html =~ "@#{handle_for(ctx.one)}"
      assert html =~ "@#{handle_for(ctx.two)}"
      refute html =~ ~s(>@alice</span>)
    end
  end

  # The roster is the notifier's (`Notifications.mention_roster/2`): the
  # content org's members, any global role, plus membership-less accounts on
  # the default org only, as `Scoping.effective_tier/2` reads them (#3047) —
  # not everyone whose GLOBAL role is editor or admin — and of those, only the
  # people who can open a thread on the document's type: an admin or an
  # editor whose read scope covers it, never a viewer.
  describe "on a second org" do
    setup do
      site = KilnCMS.OrgFixtures.org("mention")
      other = KilnCMS.OrgFixtures.org("mention-other")
      family = surname()

      # A member of this org only, then removed from it: removal deletes the
      # row, so the account is left with no membership anywhere.
      removed = authed_user(:editor, "Alina #{family}")

      KilnCMS.Accounts.OrgMembership
      |> Ash.Seed.seed!(%{user_id: removed.id, organization_id: site.id, role: :editor})
      |> KilnCMS.Accounts.remove_org_membership!(authorize?: false)

      %{
        site: site,
        other: other,
        family: family,
        removed: removed,
        # Never a member of any org: a global editor from before sites.
        unaffiliated: authed_user(:editor, "Alison #{family}"),
        editor: member(authed_user(:viewer, "Opener #{surname()}"), site, :editor),
        # Global :viewer — reachable here through the editor membership alone.
        site_editor: member(authed_user(:viewer, "Alice #{family}"), site, :editor),
        # A member whose tier here is viewer: cannot open the thread.
        site_viewer: member(authed_user(:editor, "Alicja #{family}"), site, :viewer),
        # Global :editor, but a member of the OTHER org only.
        outsider: member(authed_user(:editor, "Alicia #{family}"), other, :editor)
      }
    end

    defp member(user, org, role) do
      Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: org.id,
        role: role
      })

      user
    end

    defp open_org_composer(ctx) do
      target =
        CMS.create_page!(
          %{
            title: "Mentions spec",
            slug: "mentions-#{System.unique_integer([:positive])}",
            blocks: [%{"_type" => "quote", "text" => "First block"}]
          },
          actor: ctx.editor,
          tenant: ctx.site
        )

      {:ok, lv, _html} =
        ctx.conn
        |> org_conn(ctx.site)
        |> log_in(ctx.editor)
        |> live(~p"/editor/content/page/#{target.id}")

      render_click(lv, "comment_open", %{"bid" => block_id(target)})
      lv
    end

    test "suggests an editor member of this org whose global role is viewer", ctx do
      html = ctx |> open_org_composer() |> write("@alice")

      assert html =~ "Alice #{ctx.family}"

      # And the notifier would resolve that handle to her.
      assert [%{id: id}] =
               Mentions.resolve(
                 "@#{handle_for(ctx.family)}",
                 KilnCMS.Notifications.mention_roster(ctx.site, "page")
               )

      assert id == ctx.site_editor.id
    end

    # A viewer cannot open the thread a mention would mail them an excerpt of.
    test "does not suggest a member whose tier on this org is viewer", ctx do
      html = ctx |> open_org_composer() |> write("@ali")

      assert html =~ "Alice #{ctx.family}"
      refute html =~ "Alicja #{ctx.family}"

      refute ctx.site_viewer.id in Enum.map(
               KilnCMS.Notifications.mention_roster(ctx.site, "page"),
               & &1.id
             )
    end

    test "does not suggest a global editor whose only membership is another org", ctx do
      html = ctx |> open_org_composer() |> write("@ali")

      assert html =~ "Alice #{ctx.family}"
      refute html =~ "Alicia #{ctx.family}"

      refute ctx.outsider.id in Enum.map(
               KilnCMS.Notifications.mention_roster(ctx.site, "page"),
               & &1.id
             )
    end

    test "does not suggest someone removed from this org, their only one", ctx do
      html = ctx |> open_org_composer() |> write("@ali")

      # Not vacuous: the dropdown is open, on this org's member.
      assert html =~ "Alice #{ctx.family}"
      refute html =~ "Alina #{ctx.family}"

      for org <- [ctx.site, ctx.other] do
        refute ctx.removed.id in Enum.map(
                 KilnCMS.Notifications.mention_roster(org, "page"),
                 & &1.id
               )
      end
    end

    test "does not suggest an account with no membership anywhere", ctx do
      html = ctx |> open_org_composer() |> write("@ali")

      assert html =~ "Alice #{ctx.family}"
      refute html =~ "Alison #{ctx.family}"

      refute ctx.unaffiliated.id in Enum.map(
               KilnCMS.Notifications.mention_roster(ctx.site, "page"),
               & &1.id
             )
    end

    # Scoping's legacy rule: a membership-less account keeps its global role
    # on the default org, so it is mentionable there while that role is
    # editorial. Removal from a site demotes the account's global role to
    # viewer, so the removed member is not: a viewer cannot open the thread.
    test "on the default org, does suggest an account with no membership anywhere", ctx do
      {lv, _page} = open_composer(ctx.conn, authed_user(:editor, "Opener #{surname()}"))
      html = write(lv, "@ali")

      assert html =~ "Alison #{ctx.family}"
      refute html =~ "Alina #{ctx.family}"
      refute html =~ "Alicia #{ctx.family}"
    end
  end

  describe "picking one" do
    setup do
      family = surname()
      %{family: family, alice: authed_user(:editor, "Alice #{family}")}
    end

    test "replaces the partial handle and leaves the author mid-sentence", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      handle = handle_for(ctx.family)

      write(lv, "Can you check @ali")
      html = render_click(lv, "mention_pick", %{"handle" => handle})

      assert html =~ "Can you check @#{handle} "
      # Picking closes the dropdown; nothing is left hovering over the composer.
      refute html =~ "Alice #{ctx.family}</span>"
    end

    test "the comment that gets sent carries the handle, and it resolves", ctx do
      {lv, target} = open_composer(ctx.conn, ctx.editor)
      handle = handle_for(ctx.family)

      write(lv, "Over to you @ali")
      render_click(lv, "mention_pick", %{"handle" => handle})
      render_click(lv, "comment_add", %{"bid" => block_id(target)})

      assert [comment] = CMS.list_comments_for!("page", target.id, actor: ctx.editor)
      # The composer's trailing space is gone: Ash trims a string attribute on
      # the way in, which is why the assertion is on the stored body rather
      # than on what was typed.
      assert comment.body == "Over to you @#{handle}"
      assert [%{id: id}] = Mentions.resolve(comment.body, [ctx.alice])
      assert id == ctx.alice.id
    end

    test "picking with no draft at all is ignored, not fatal", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      assert render_click(lv, "mention_pick", %{"handle" => "someone"}) =~ "Mentions spec"
    end

    test "a pick with no handle is ignored", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      assert render_click(lv, "mention_pick", %{}) =~ "Mentions spec"
    end
  end

  # An empty dropdown and a roster that could not be read look alike; only one
  # of them means nobody is there to mention.
  describe "when the roster cannot be read (#3052)" do
    @unavailable "Mention suggestions couldn&#39;t be loaded"

    defp discussion(unavailable?) do
      render_component(&KilnCMSWeb.BlockDiscussionComponents.block_discussion/1,
        block_id: "b1",
        comments: [],
        open?: true,
        mentions_unavailable?: unavailable?
      )
    end

    test "the composer says suggestions couldn't be loaded" do
      html = discussion(true)

      assert html =~ @unavailable
      assert html =~ ~s(aria-describedby="mentions-unavailable-b1")
      assert html =~ ~s(id="mentions-unavailable-b1")
    end

    test "a roster that was read says nothing" do
      html = discussion(false)

      refute html =~ @unavailable
      refute html =~ "aria-describedby"
    end

    test "the mount maps a failed read to no suggestions and the notice" do
      assert KilnCMSWeb.ContentEditorLive.mention_roster_assigns(:error) ==
               [mention_roster: [], mentions_unavailable?: true]

      roster = [%{id: "someone"}]

      assert KilnCMSWeb.ContentEditorLive.mention_roster_assigns({:ok, roster}) ==
               [mention_roster: roster, mentions_unavailable?: false]
    end

    test "an editor whose roster was read shows no notice", ctx do
      {lv, _page} = open_composer(ctx.conn, ctx.editor)
      refute render(lv) =~ @unavailable
    end
  end
end
