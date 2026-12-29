defmodule KilnCMSWeb.FailedMembershipReadTest do
  @moduledoc """
  What a signed-in person is sent while their memberships can't be read
  (`KilnCMS.Accounts.Scoping.LookupError`): the public copy of a public page,
  and an error, never a page, from the console.
  """
  use KilnCMSWeb.ConnCase, async: true

  import Ecto.Query, only: [from: 2]
  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.SecondFactorFixtures
  import KilnCMS.Test.FailingReads
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.Scoping.LookupError
  alias KilnCMS.Accounts.Token
  alias KilnCMS.Accounts.TwoFactorRequirement
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.CMS.Page

  @moduletag :capture_log

  @gated_body "What members read"

  defp gated_page!(site) do
    page!(site, "For members", %{
      audience: hd(Audiences.gated()),
      blocks: [%{"_type" => "heading", "text" => @gated_body, "level" => 2}]
    })
  end

  defp page!(site, title, attrs \\ %{}) do
    Ash.Seed.seed!(
      Page,
      Map.merge(
        %{
          title: title,
          slug: "fmr-#{System.unique_integer([:positive])}",
          state: :published,
          org_id: site.id
        },
        attrs
      )
    )
  end

  # What the endpoint answers: a raise is the status it is rendered with.
  defp status(fun) do
    fun.().status
  rescue
    error -> Plug.Exception.status(error)
  end

  # A timeout that depends on the tier, set long before now.
  defp tiered_timeout!(site) do
    CMS.save_site_session_policy!(
      %{idle_timeout_minutes: 60, admin_idle_timeout_minutes: 15},
      authorize?: false,
      tenant: site.id
    )

    KilnCMS.Repo.query!(
      "UPDATE site_session_policy SET policy_changed_at = (now() AT TIME ZONE 'utc') - interval '1 day' WHERE org_id = $1",
      [Ecto.UUID.dump!(site.id)]
    )

    KilnCMS.Cache.bust_session_policy(site.id)
  end

  defp token_row(conn) do
    jti = conn |> Plug.Conn.get_session(:user_token) |> Token.peeked_jti()

    KilnCMS.Repo.one!(
      from(t in Token,
        where: t.jti == ^jti,
        select: map(t, [:jti, :purpose, :last_used_at, :revoked_reason])
      )
    )
  end

  test "a public page is served, a gated one is not", %{conn: conn} do
    site = org("fmr-public")
    reader = viewer(site)
    public = page!(site, "For everyone")
    gated = gated_page!(site)
    conn = signed_in(conn, reader, site)

    error_reads(:org_membership, fn ->
      assert conn |> get(~p"/#{public.slug}") |> html_response(200) =~ "For everyone"
      refute conn |> get(~p"/#{gated.slug}") |> Map.fetch!(:resp_body) =~ @gated_body
    end)
  end

  test "the console answers 503, and opens once the read works", %{conn: conn} do
    site = org("fmr-console")
    conn = signed_in(conn, editor(site), site)

    status =
      error_reads(:org_membership, fn ->
        try do
          get(conn, ~p"/editor").status
        rescue
          error -> Plug.Exception.status(error)
        end
      end)

    assert status == 503
    assert conn |> get(~p"/editor") |> html_response(200)
  end

  # Both gates need the tier, and neither may be skipped: the page is the one
  # an anonymous visitor gets, for this request only.
  for {gate, policy} <- [
        {"a second-factor policy", :second_factor},
        {"a timeout that depends on the tier", :idle}
      ] do
    describe "on a site with #{gate}" do
      setup %{conn: conn} do
        site = org("fmr-gate-#{unquote(policy)}")

        case unquote(policy) do
          :second_factor -> policy_row!(site, :editors)
          :idle -> tiered_timeout!(site)
        end

        reader = viewer(site)

        reader.id
        |> KilnCMS.Accounts.get_org_membership!(site.id, authorize?: false)
        |> Ash.Seed.update!(%{audiences: [hd(Audiences.gated())]})

        # A page that may write the session first, so the browser holds its
        # cookie: the public pages never send one.
        warm = conn |> signed_in(reader, site) |> get(~p"/account")
        %{site: site, reader: reader, conn: warm |> recycle() |> org_conn(site)}
      end

      test "a public page is served signed out, once, and nothing is ended", ctx do
        public = page!(ctx.site, "For everyone")
        gated = gated_page!(ctx.site)
        warm = get(ctx.conn, ~p"/#{public.slug}")
        assert warm.assigns.current_user.id == ctx.reader.id
        assert ctx.conn |> get(~p"/#{gated.slug}") |> html_response(200) =~ @gated_body
        token = token_row(warm)
        conn = warm |> recycle() |> org_conn(ctx.site)

        error_reads(:org_membership, fn ->
          served = get(conn, ~p"/#{public.slug}")
          assert html_response(served, 200) =~ "For everyone"
          assert served.assigns.current_user == nil
          assert get_resp_header(served, "cache-control") == ["private, no-store"]
          assert get_resp_header(served, "etag") == []
          assert get_resp_header(served, "set-cookie") == []
          assert get_session(served, :user_token) == get_session(warm, :user_token)

          refused = get(conn, ~p"/#{gated.slug}")
          assert refused.assigns.current_user == nil
          refute refused.resp_body =~ @gated_body
          assert get_resp_header(refused, "cache-control") == ["private, no-store"]
        end)

        assert token_row(warm) == token

        # The next request is judged again, and what others get is cacheable.
        assert get(conn, ~p"/#{public.slug}").assigns.current_user.id == ctx.reader.id
        anonymous = build_conn() |> org_conn(ctx.site) |> get(~p"/#{public.slug}")
        assert ["public" <> _] = get_resp_header(anonymous, "cache-control")
      end

      test "the join page is served and mounted signed out", ctx do
        error_reads(:org_membership, fn ->
          assert {:ok, view, _html} = live(ctx.conn, ~p"/membership")
          assert :sys.get_state(view.pid).socket.assigns.current_user == nil
        end)

        {:ok, view, _html} = live(ctx.conn, ~p"/membership")
        assert :sys.get_state(view.pid).socket.assigns.current_user.id == ctx.reader.id
      end

      test "an image is served as to a visitor", ctx do
        image = ~p"/media/#{Ash.UUID.generate()}/t/w_100"

        error_reads(:org_membership, fn ->
          answer = get(ctx.conn, image)
          assert answer.status in [400, 404]
          assert answer.assigns.current_user == nil
        end)
      end

      test "everything that is not the public site fails", ctx do
        for path <- [~p"/editor", ~p"/account", ~p"/editor/account/export.json"] do
          assert error_reads(:org_membership, fn -> status(fn -> get(ctx.conn, path) end) end) ==
                   503,
                 "#{path} was answered"
        end
      end
    end
  end

  # A raise in a page's own process closes it, and one policy change reaches
  # every open page of the site.
  describe "a page that is already open" do
    test "keeps its second-factor standing and looks again soon", %{conn: conn} do
      site = org("fmr-lv-factor")
      policy_row!(site, :editors, grace_days: 30, since: DateTime.utc_now())
      {:ok, view, _html} = conn |> signed_in(editor(site), site) |> live(~p"/account")
      assert {:grace, deadline} = assigns(view).second_factor_status

      # Told of a stricter policy, which only the message carries.
      strict =
        TwoFactorRequirement.from_row(%{
          required_for: :editors,
          grace_days: 0,
          admin_required_since: long_ago(),
          editor_required_since: long_ago(),
          viewer_required_since: nil,
          policy_changed_at: long_ago()
        })

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          error_reads(:org_membership, fn ->
            send(view.pid, {:second_factor_policy_changed, strict})
            assert assigns(view).second_factor_status == {:grace, deadline}
            assert wait_ms(view, :kiln_second_factor) in 1..65_000

            send(view.pid, :second_factor_deadline)
            assert assigns(view).second_factor_status == {:grace, deadline}
            assert wait_ms(view, :kiln_second_factor) in 1..65_000
          end)
        end)

      # Once, not on every look.
      assert length(String.split(log, "Second-factor re-check put off")) == 2

      # The next look is owed the policy the page was told about.
      send(view.pid, :second_factor_deadline)
      assert_redirect(view, KilnCMSWeb.SecondFactorGate.main_setup_url(), 2_000)
    end

    test "whose idle time is past every timeout goes to sign-in, whatever the tier",
         %{conn: conn} do
      {view, conn, jti} = idle_page!(conn, 2 * 3600)

      error_reads(:org_membership, fn ->
        send(view.pid, {:kiln_idle_check, jti})
        assert_redirect(view, ~p"/sign-in", 2_000)
      end)

      assert token_row(conn).revoked_reason == "idle"
    end

    test "whose idle time is inside every timeout is still in use, whatever the tier",
         %{conn: conn} do
      {view, conn, jti} = idle_page!(conn, 300)
      before = token_row(conn)

      error_reads(:org_membership, fn ->
        send(view.pid, {:kiln_idle_check, jti})
        refute idle(view).unread?
        assert token_row(conn) == before
        view |> with_target(".bell") |> render_click("push_state", %{})
        assert token_row(conn) == before
        view |> with_target(".bell") |> render_click("mark-all-read", %{})
        refute idle(view).unread?
      end)

      assert DateTime.after?(token_row(conn).last_used_at, before.last_used_at)
    end
  end

  # The session is idle for longer than an administrator may be and shorter than
  # an editor may: only the tier can say.
  describe "an event or a patch while an idle check is owed" do
    test "is dropped, notes no use, and asks at most once in five seconds", %{conn: conn} do
      {view, conn, jti} = idle_page!(conn, 1800)
      before = token_row(conn)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          error_reads(:org_membership, fn ->
            send(view.pid, {:kiln_idle_check, jti})
            assert idle(view).past?

            reads =
              count_token_reads(fn ->
                for _key <- 1..10, do: render_patch(view, ~p"/editor/security-log?type=sign_in")
                for _key <- 1..10, do: render_hook(view, "no_such_event", %{})
                # A component's event reaches the page by message.
                for _key <- 1..10,
                    do: view |> with_target(".bell") |> render_click("mark-all-read", %{})

                :sys.get_state(view.pid)
              end)

            assert reads == 0
            assert_push_event(view, "kiln:undecided", %{send_again: false})
            assert wait_ms(view, :kiln_idle) in 1..5_000

            # The next attempt is due: one event makes it, and is dropped too.
            due!(view)
            assert count_token_reads(fn -> render_hook(view, "no_such_event", %{}) end) == 1
          end)
        end)

      assert length(String.split(log, "Idle re-check put off")) == 2
      # Neither ended nor given more time.
      assert token_row(conn) == before

      # Read: an administrator idle for that long is signed out, by the event.
      due!(view)
      render_hook(view, "no_such_event", %{})
      assert_redirect(view, ~p"/sign-in", 2_000)
      assert token_row(conn).revoked_reason == "idle"
    end

    test "is taken in again once the session proves active", %{conn: conn} do
      {view, conn, jti} = idle_page!(conn, 1800)

      error_reads(:org_membership, fn ->
        send(view.pid, {:kiln_idle_check, jti})
        render_patch(view, ~p"/editor/security-log?type=sign_in")
      end)

      assert missed?(view)
      # Another tab was used, a while ago.
      used!(jti, 120)
      before = token_row(conn)
      send(view.pid, {:kiln_idle_check, jti})
      assert_push_event(view, "kiln:decided", %{})
      refute missed?(view)
      assert token_row(conn) == before

      render_patch(view, ~p"/editor/security-log?type=sign_out")
      assert DateTime.after?(token_row(conn).last_used_at, before.last_used_at)
    end

    test "while the token row can't be read: acts until the shortest timeout, notes no use",
         %{conn: conn} do
      {view, conn, jti} = idle_page!(conn, 300)
      # What the page knows of the session's use.
      send(view.pid, {:kiln_idle_check, jti})
      refute idle(view).unread?
      before = token_row(conn)

      error_reads(
        :token,
        fn ->
          send(view.pid, {:kiln_idle_check, jti})
          assert idle(view).unread?
          refute idle(view).past?

          # Inside it: taken in, not noted.
          render_patch(view, ~p"/editor/security-log?type=sign_in")
          refute missed?(view)

          # Past it, by the page's own clock: dropped.
          known_use!(view, 16 * 60)
          render_patch(view, ~p"/editor/security-log?type=sign_out")
          assert missed?(view)

          view |> with_target(".bell") |> render_click("mark-all-read", %{})
          assert missed?(view)
        end,
        action: :session_activity
      )

      assert token_row(conn) == before

      used!(jti, 1800)
      due!(view)
      send(view.pid, {:kiln_idle_component_dropped})
      assert_redirect(view, ~p"/sign-in", 2_000)
      assert token_row(conn).revoked_reason == "idle"
    end

    test "a component's event is not handled once the session is past it", %{conn: conn} do
      {view, _conn, jti} = idle_page!(conn, 1800)
      parent = self()

      :sys.replace_state(view.pid, fn state ->
        send(parent, {:before, KilnCMSWeb.IdleSession.component_event("save")})
        state
      end)

      assert_receive {:before, true}

      error_reads(:org_membership, fn ->
        # The use that call noted is taken back.
        :sys.get_state(view.pid)
        used!(jti, 1800)
        send(view.pid, {:kiln_idle_check, jti})

        :sys.replace_state(view.pid, fn state ->
          send(parent, {:held, KilnCMSWeb.IdleSession.component_event("save")})
          send(parent, {:held, KilnCMSWeb.IdleSession.component_event("push_state")})
          state
        end)

        assert_receive {:held, false}
        assert_receive {:held, false}
        assert missed?(view)
      end)
    end

    test "the content editor's typing is sent again and saved", %{conn: conn} do
      site = org("fmr-lv-typing")
      tiered_timeout!(site)
      admin = admin_member(site)

      page =
        CMS.create_page!(%{title: "Before", slug: "fmr-typing"}, actor: admin, tenant: site.id)

      conn = signed_in(conn, admin, site)
      {:ok, view, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
      %{jti: jti} = token_row(conn)
      title = fn text -> view |> form("#page-editor", form: %{title: text}) |> render_change() end

      used!(jti, 1800)

      error_reads(:org_membership, fn ->
        send(view.pid, {:kiln_idle_check, jti})
        # Not drawn again, so the browser keeps what was typed.
        refute title.("Typed meanwhile") =~ "Typed meanwhile"
        assert_push_event(view, "kiln:undecided", %{send_again: false})
      end)

      used!(jti, 60)
      send(view.pid, {:kiln_idle_check, jti})
      assert_push_event(view, "kiln:undecided", %{send_again: true})

      # Anything else would draw the old text over the new.
      refute title.("Typed later") =~ "Typed later"

      [stamp] =
        Regex.run(~r/name="_form_version" value="([^"]*)"/, render(view), capture: :all_but_first)

      html =
        render_hook(view, "recover_form", %{
          "_form_version" => stamp,
          "_form_unsaved" => Jason.encode!(%{"names" => ["form[title]"]}),
          "form" => %{"title" => "Typed meanwhile", "slug" => page.slug}
        })

      assert_push_event(view, "kiln:decided", %{})
      assert html =~ "Typed meanwhile"
      send(view.pid, :autosave)
      render(view)
      assert CMS.get_page!(page.id, actor: admin, tenant: site.id).title == "Typed meanwhile"
    end
  end

  # The answer about the session was ahead of the word that a component's event was
  # dropped.
  test "what a component was not given is asked for though the page was given back", %{
    conn: conn
  } do
    site = org("fmr-lv-dropped")
    tiered_timeout!(site)
    admin = admin_member(site)

    page =
      CMS.create_page!(%{title: "Before", slug: "fmr-dropped"}, actor: admin, tenant: site.id)

    conn = signed_in(conn, admin, site)
    {:ok, view, _html} = live(conn, ~p"/editor/content/page/#{page.id}")
    %{jti: jti} = token_row(conn)
    held? = fn -> KilnCMSWeb.PageHold.held?(:sys.get_state(view.pid).socket) end

    used!(jti, 1800)

    error_reads(:org_membership, fn ->
      send(view.pid, {:kiln_idle_check, jti})
      assert idle(view).unread?
    end)

    used!(jti, 60)

    :sys.replace_state(view.pid, fn state ->
      send(self(), {:kiln_idle_check, jti})
      false = KilnCMSWeb.IdleSession.component_event("change")
      state
    end)

    assert_push_event(view, "kiln:undecided", %{send_again: true})
    assert held?.()
    refute idle(view).unread?

    # Nothing unsaved in the form itself: it is left as it was.
    [stamp] =
      Regex.run(~r/name="_form_version" value="([^"]*)"/, render(view), capture: :all_but_first)

    render_hook(view, "recover_form", %{
      "_form_version" => stamp,
      "_form_unsaved" => Jason.encode!(%{"names" => []}),
      "form" => %{"title" => "Before", "slug" => page.slug}
    })

    assert_push_event(view, "kiln:decided", %{})
    refute held?.()
    refute :sys.get_state(view.pid).socket.assigns.conflict
  end

  describe "a held account that can't be read again" do
    setup do
      site = org("fmr-held")
      policy_row!(site, :editors)
      %{site: site, user: editor(site)}
    end

    test "stays held", %{site: site, user: user} do
      assert KilnCMSWeb.SecondFactorGate.held?(user, site.id)

      error_reads(:user, fn ->
        assert KilnCMSWeb.SecondFactorGate.held?(user, site.id)
      end)
    end

    test "is not held once it is gone", %{site: site, user: user} do
      gone = %{user | id: Ash.UUID.generate()}
      source = {:editor, :member, %{inserted_at: long_ago()}}
      refute KilnCMSWeb.SecondFactorGate.held?(gone, site.id, tier_source: source)
    end
  end

  describe "the status" do
    test "is 503 from an action too, and no other error's changes" do
      error = LookupError.exception(user_id: "u", org_id: "o", kind: "K")
      other = Ash.Error.to_error_class(RuntimeError.exception("boom"))

      assert %Ash.Error.Unknown{} = wrapped = Ash.Error.to_error_class(error)
      assert Plug.Exception.status(wrapped) == 503
      assert Plug.Exception.status(other) == 500
    end

    test "a write whose policy needs the tier", %{conn: _conn} do
      site = org("fmr-write")
      writer = editor(site)
      page = page!(site, "Theirs")

      assert error_reads(:org_membership, fn ->
               status(fn ->
                 {:error, error} =
                   CMS.update_page(page, %{title: "Changed"}, actor: writer, tenant: site.id)

                 raise error
               end)
             end) == 503
    end

    test "JSON:API and GraphQL name neither the account nor the site" do
      error = LookupError.exception(user_id: "user-id", org_id: "org-id", kind: "K")
      class = Ash.Error.to_error_class(error)

      assert [%{status_code: 503, code: "temporarily_unavailable", detail: detail}] =
               AshJsonApi.Error.to_json_api_errors(CMS, Page, class, :read)

      refute detail =~ "-id"

      assert %{code: "temporarily_unavailable", message: message} =
               AshGraphql.Error.to_error(error)

      refute message =~ "-id"
    end
  end

  # The APIs, over HTTP. The caller is a member whose tier the policies need.
  describe "an API request" do
    # A key is minted on a console whose address is declared.
    @describetag :console_host_declared

    setup do
      site = org("fmr-api")
      caller = admin_member(site)
      page = page!(site, "Theirs")

      minter =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "fmr-minter-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      token =
        caller.id
        |> KilnCMS.Accounts.mint_api_key!(
          "fmr",
          DateTime.add(DateTime.utc_now(), 30, :day),
          %{access: :read_write},
          actor: minter
        )
        |> Ash.Resource.get_metadata(:plaintext_api_key)

      %{site: site, page: page, token: token}
    end

    # The body is read back from what the endpoint sent, raised or returned.
    defp answer(ctx, type, fun) do
      conn =
        build_conn()
        |> org_conn(ctx.site)
        |> put_req_header("authorization", "Bearer " <> ctx.token)
        |> put_req_header("accept", type)
        |> put_req_header("content-type", type)

      try do
        sent = fun.(conn)
        {sent.status, Jason.decode!(sent.resp_body)}
      rescue
        _raised ->
          assert_received {ref, {status, _headers, body}} when is_reference(ref)
          {status, Jason.decode!(body)}
      end
    end

    defp title(ctx), do: KilnCMS.Repo.reload!(ctx.page).title

    test "to JSON:API answers 503 temporarily_unavailable, read and write", ctx do
      json = "application/vnd.api+json"
      read = &get(&1, "/api/json/pages/#{ctx.page.id}")

      body =
        Jason.encode!(%{
          data: %{type: "page", id: ctx.page.id, attributes: %{title: "Changed"}}
        })

      write = &patch(&1, "/api/json/pages/#{ctx.page.id}", body)

      for request <- [read, write] do
        assert {503, %{"errors" => [error]}} =
                 error_reads(:org_membership, fn -> answer(ctx, json, request) end)

        assert %{"status" => "503", "code" => "temporarily_unavailable", "detail" => detail} =
                 error

        assert detail == KilnCMSWeb.AshLookupErrors.message()
      end

      assert title(ctx) == "Theirs"
      assert {200, _} = answer(ctx, json, read)
      assert {200, _} = answer(ctx, json, write)
      assert title(ctx) == "Changed"
    end

    test "to GraphQL answers a top-level temporarily_unavailable, read and write", ctx do
      gql = fn query -> &post(&1, "/gql", Jason.encode!(%{query: query})) end
      read = gql.(~s|{ pageBySlug(slug: "#{ctx.page.slug}", locale: "en") { title } }|)

      write =
        gql.(
          ~s|mutation { updatePage(id: "#{ctx.page.id}", input: {title: "Changed"}) { result { title } errors { code } } }|
        )

      for request <- [read, write] do
        assert {200, %{"errors" => [error]}} =
                 error_reads(:org_membership, fn -> answer(ctx, "application/json", request) end)

        assert error["code"] == "temporarily_unavailable"
        assert error["message"] == KilnCMSWeb.AshLookupErrors.message()
      end

      assert title(ctx) == "Theirs"

      assert {200, %{"data" => %{"pageBySlug" => %{"title" => _}}}} =
               answer(ctx, "application/json", read)

      assert {200, %{"data" => %{"updatePage" => %{"errors" => []}}}} =
               answer(ctx, "application/json", write)

      assert title(ctx) == "Changed"
    end

    test "to MCP answers 503 temporarily_unavailable, read, write and the tool list", ctx do
      # A tool edits no published page.
      ctx = %{ctx | page: page!(ctx.site, "Theirs", %{state: :draft})}

      call = fn tool, arguments ->
        &post(
          &1,
          "/mcp",
          Jason.encode!(%{
            jsonrpc: "2.0",
            id: 1,
            method: "tools/call",
            params: %{name: tool, arguments: arguments}
          })
        )
      end

      read =
        call.("read_pages", %{filter: %{field: "slug", operator: "eq", value: ctx.page.slug}})

      write = call.("update_page", %{id: ctx.page.id, input: %{title: "Changed"}})

      list = &post(&1, "/mcp", ~s({"jsonrpc":"2.0","id":1,"method":"tools/list"}))

      for request <- [read, write, list] do
        assert {503, %{"errors" => [%{"code" => "temporarily_unavailable"}]}} =
                 error_reads(:org_membership, fn -> answer(ctx, "application/json", request) end)
      end

      assert title(ctx) == "Theirs"

      for request <- [read, write] do
        assert {200, %{"result" => %{"isError" => false}}} =
                 answer(ctx, "application/json", request)
      end

      assert title(ctx) == "Changed"
    end

    test "a 503 with another cause keeps its own code" do
      assert %{errors: [%{code: "service_unavailable"}]} =
               KilnCMSWeb.ErrorJSON.render("503.json", %{reason: %RuntimeError{message: "no"}})
    end
  end

  defp admin_member(site) do
    user = editor(site)

    user.id
    |> KilnCMS.Accounts.get_org_membership!(site.id, authorize?: false)
    |> Ash.Seed.update!(%{role: :admin})

    user
  end

  # An open page of a site whose timeout depends on the tier, its session last
  # used `seconds` ago.
  defp idle_page!(conn, seconds) do
    site = org("fmr-lv-idle")
    tiered_timeout!(site)
    conn = signed_in(conn, admin_member(site), site)
    {:ok, view, _html} = live(conn, ~p"/editor/security-log")
    %{jti: jti} = token_row(conn)
    used!(jti, seconds)
    {view, conn, jti}
  end

  defp used!(jti, seconds_ago) do
    KilnCMS.Repo.query!(
      "UPDATE tokens SET last_used_at = (now() AT TIME ZONE 'utc') - make_interval(secs => $1) WHERE jti = $2",
      [seconds_ago * 1.0, jti]
    )
  end

  defp missed?(view),
    do: KilnCMSWeb.PageHold.missed?(:sys.get_state(view.pid).socket)

  defp idle(view), do: :sys.get_state(view.pid).socket.private.kiln_idle

  defp update_idle(view, change) do
    :sys.replace_state(view.pid, fn state ->
      update_in(state.socket.private.kiln_idle, change)
    end)
  end

  # As if five seconds had passed since the last look.
  defp due!(view), do: update_idle(view, &%{&1 | checked_at: &1.checked_at - 5_000})

  defp known_use!(view, seconds_ago) do
    at = System.monotonic_time(:millisecond) - seconds_ago * 1000
    update_idle(view, &%{&1 | last_use_at: at})
  end

  # Unlike `count_reads/3`, none is an answer.
  defp count_token_reads(fun) do
    count_reads(:token, fun, action: :session_activity)
  rescue
    RuntimeError -> 0
  end

  defp assigns(view), do: :sys.get_state(view.pid).socket.assigns

  # How long until the page looks again, `false` when it never will.
  defp wait_ms(view, key),
    do: Process.read_timer(:sys.get_state(view.pid).socket.private[key].timer)
end
