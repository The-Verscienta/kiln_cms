defmodule KilnCMSWeb.EditorialReadScopeLiveTest do
  @moduledoc """
  The console follows the editorial read scope (`readable_types`) for
  comments and tasks: an editor scoped to posts sees no page thread, pin,
  task, calendar chip, overview count or badge, is offered no composer or
  task form on a published page (and is refused if they send one anyway),
  is not offered as a page task's assignee, and is not suggested for an
  `@mention` on a page.
  """
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS

  @password "password123456"

  defp unique, do: System.unique_integer([:positive])

  defp authed_user(role, attrs \\ %{}) do
    email = "scope-live-#{unique()}@example.com"

    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: email,
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role,
          name: "Scope#{unique()} Person"
        },
        attrs
      )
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

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp blocks, do: [%{"_type" => "quote", "text" => "First block"}]

  defp page!(actor),
    do:
      CMS.create_page!(
        %{title: "Scoped page #{unique()}", slug: "sp-#{unique()}", blocks: blocks()},
        actor: actor
      )

  defp post!(actor),
    do:
      CMS.create_post!(
        %{title: "Scoped post #{unique()}", slug: "spo-#{unique()}", blocks: blocks()},
        actor: actor
      )

  defp block_id(record), do: record.blocks |> hd() |> Map.fetch!(:value) |> Map.fetch!(:id)

  defp comment!(type, record, body, actor) do
    CMS.add_comment!(
      %{content_type: type, content_id: record.id, block_id: block_id(record), body: body},
      actor: actor
    )
  end

  defp drain, do: KilnCMS.DataCase.drain_oban()

  setup do
    admin = authed_user(:admin)
    scoped = authed_user(:editor, %{readable_types: ["post"]})
    %{admin: admin, scoped: scoped}
  end

  describe "the content editor on a published page" do
    setup ctx do
      published = ctx.admin |> page!() |> CMS.publish_page!(actor: ctx.admin)
      body = "Page-only remark #{unique()}"
      comment!("page", published, body, ctx.admin)

      CMS.assign_task!(
        %{content_type: "page", content_id: published.id, assignee_id: ctx.admin.id, note: body},
        actor: ctx.admin
      )

      drain()
      %{published: published, body: body}
    end

    test "shows a scoped editor no thread, no composer and no task form", ctx do
      {:ok, lv, html} =
        ctx.conn |> log_in(ctx.scoped) |> live(~p"/editor/content/page/#{ctx.published.id}")

      refute html =~ ctx.body
      refute html =~ "+ Assign"

      html = render_click(lv, "comment_open", %{"bid" => block_id(ctx.published)})
      refute html =~ ctx.body
      refute has_element?(lv, "#composer-#{block_id(ctx.published)}")
      refute html =~ "Create task"
      assert html =~ "Your role doesn&#39;t include discussions on this content type."
    end

    test "refuses a comment pushed by hand, and writes nothing", ctx do
      {:ok, lv, _html} =
        ctx.conn |> log_in(ctx.scoped) |> live(~p"/editor/content/page/#{ctx.published.id}")

      render_click(lv, "comment_open", %{"bid" => block_id(ctx.published)})
      render_change(lv, "comment_draft", %{"comment_body" => "Sneaking in"})
      html = render_click(lv, "comment_add", %{"bid" => block_id(ctx.published)})

      assert html =~ "Couldn&#39;t add comment."
      assert [_only] = CMS.list_comments_for!("page", ctx.published.id, actor: ctx.admin)
    end

    test "shows the admin the thread, the composer and the task form", ctx do
      {:ok, lv, html} =
        ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/content/page/#{ctx.published.id}")

      assert html =~ ctx.body
      assert html =~ "+ Assign"

      render_click(lv, "comment_open", %{"bid" => block_id(ctx.published)})
      assert has_element?(lv, "#composer-#{block_id(ctx.published)}")
    end

    test "a scoped editor cannot open a draft page at all", ctx do
      draft = page!(ctx.admin)

      assert_raise Ash.Error.Invalid, fn ->
        ctx.conn |> log_in(ctx.scoped) |> live(~p"/editor/content/page/#{draft.id}")
      end
    end
  end

  describe "the content editor's pickers" do
    test "a page's assignee picker leaves out an editor scoped away; a post's offers them",
         ctx do
      page = page!(ctx.admin)
      post = post!(ctx.admin)

      {:ok, lv, _html} =
        ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/content/page/#{page.id}")

      refute render_click(lv, "task_assign_open") =~ ctx.scoped.name

      {:ok, lv, _html} =
        ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/content/post/#{post.id}")

      assert render_click(lv, "task_assign_open") =~ ctx.scoped.name
    end

    test "a page's @ dropdown leaves out an editor scoped away; a post's offers them", ctx do
      page = page!(ctx.admin)
      post = post!(ctx.admin)
      [first | _] = String.split(ctx.scoped.name)
      typed = "@" <> String.downcase(first)

      for {type, record, expected?} <- [{"page", page, false}, {"post", post, true}] do
        {:ok, lv, _html} =
          ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/content/#{type}/#{record.id}")

        render_click(lv, "comment_open", %{"bid" => block_id(record)})
        html = render_change(lv, "comment_draft", %{"comment_body" => typed})

        assert html =~ ctx.scoped.name == expected?,
               "the #{type} dropdown #{if expected?, do: "missed", else: "offered"} them"
      end
    end
  end

  describe "the task views" do
    setup ctx do
      page = page!(ctx.admin)
      note = "Page task note #{unique()}"

      # Assigned while unscoped, then their scope narrows to posts.
      assignee = authed_user(:editor)

      CMS.assign_task!(
        %{
          content_type: "page",
          content_id: page.id,
          block_id: block_id(page),
          assignee_id: assignee.id,
          note: note,
          due_on: Date.utc_today()
        },
        actor: ctx.admin
      )

      Ash.Seed.seed!(OrgMembership, %{
        user_id: assignee.id,
        organization_id: Accounts.default_org_id(),
        role: :editor,
        readable_types: ["post"]
      })

      drain()
      %{page: page, note: note, assignee: assignee}
    end

    test "my tasks and the team view leave out a page task; the admin sees it", ctx do
      for view <- ["", "?view=team"] do
        {:ok, _lv, html} =
          ctx.conn |> log_in(ctx.assignee) |> live("/editor/tasks" <> view)

        # The note only: the title also sits in the bell, on the inbox row
        # the assignment wrote while they could still open the page.
        refute html =~ ctx.note

        {:ok, _lv, html} = ctx.conn |> log_in(ctx.admin) |> live("/editor/tasks?view=team")
        assert html =~ ctx.note
      end
    end

    test "the sidebar badge does not count it", ctx do
      {:ok, lv, _html} = ctx.conn |> log_in(ctx.assignee) |> live(~p"/editor")
      assert has_element?(lv, "#nav-badge-tasks[hidden]")
    end

    test "the calendar has no chip for it", ctx do
      now = DateTime.utc_now()
      {from, to} = {DateTime.add(now, -2 * 86_400), DateTime.add(now, 2 * 86_400)}
      org = Accounts.default_org_id()

      chips = fn actor ->
        actor
        |> KilnCMS.CMS.Calendar.events(org, from, to)
        |> Enum.filter(&(&1.kind == :task_due and &1.id == ctx.page.id))
      end

      assert chips.(ctx.assignee) == []
      assert [_chip] = chips.(ctx.admin)
    end
  end

  describe "counts and pins" do
    test "the overview counts no page discussion for a scoped editor", ctx do
      page = page!(ctx.admin)
      comment!("page", page, "Hm?", ctx.admin)

      {:ok, _lv, html} = ctx.conn |> log_in(ctx.scoped) |> live(~p"/editor/overview")
      refute html =~ "unresolved discussion"

      {:ok, _lv, html} = ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/overview")
      assert html =~ "1 block with an unresolved discussion"
    end

    test "the preview shows a scoped editor no pin on a published page", ctx do
      published = ctx.admin |> page!() |> CMS.publish_page!(actor: ctx.admin)
      comment!("page", published, "Pin me", ctx.admin)
      pin = "?comment=#{block_id(published)}"

      {:ok, lv, _html} =
        ctx.conn |> log_in(ctx.scoped) |> live(~p"/editor/preview/page/#{published.id}")

      refute render(lv) =~ pin

      {:ok, lv, _html} =
        ctx.conn |> log_in(ctx.admin) |> live(~p"/editor/preview/page/#{published.id}")

      assert render(lv) =~ pin
    end
  end
end
