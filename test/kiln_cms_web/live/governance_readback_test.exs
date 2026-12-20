defmodule KilnCMSWeb.GovernanceReadbackTest do
  @moduledoc """
  "What consumer pages showed" on the governance trail, and in its JSON export
  (#3951).
  """
  # async: false — the trail resolves VM-global compliance settings (see
  # `GovernanceLiveTest`).
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import KilnCMS.OrgFixtures, only: [org: 1]

  import KilnCMS.ReadbackFixtures,
    only: [
      age_looks: 1,
      deliver: 0,
      draft!: 1,
      endpoint!: 1,
      last_check: 1,
      look: 1,
      page!: 1,
      serve: 1,
      shows: 1,
      stub_hook: 0,
      target!: 2,
      template: 0,
      verified_page!: 1
    ]

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.{OrgMembership, User}
  alias KilnCMS.CMS
  alias KilnCMS.CMS.{ReadbackCheck, ReadbackObservation}
  alias KilnCMSWeb.GovernanceLive.ReadbackPanel

  @password "password123456"

  setup %{conn: conn} do
    stub_hook()
    admin = authed_user(:admin)
    endpoint = endpoint!(admin)
    target = target!(endpoint, admin)
    %{admin: admin, endpoint: endpoint, target: target, conn: log_in(conn, admin)}
  end

  defp authed_user(role) do
    email = "gov-readback-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    {:ok, user} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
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

  defp trail!(conn, page) do
    {:ok, lv, _html} = live(conn, ~p"/editor/governance/page/#{page.id}")
    lv
  end

  defp export(conn, page),
    do: get(conn, ~p"/editor/governance/page/#{page.id}/export.json")

  defp seed!(page, attrs) do
    at = DateTime.utc_now()

    Ash.Seed.seed!(
      ReadbackCheck,
      Map.merge(
        %{
          org_id: page.org_id,
          document_type: "page",
          document_id: page.id,
          event: "page.updated",
          kind: :update,
          url: "https://www.example.com/blog/x",
          url_template: template(),
          expected_revision: at,
          transitioned_at: at
        },
        attrs
      )
    )
  end

  defp words(lv, id, role), do: lv |> element("#readback-#{id} [data-role=#{role}]") |> render()

  test "a consumer that answered the withdrawal and still serves the page", ctx do
    page = verified_page!(ctx.admin)
    published = last_check(page)
    CMS.unpublish_page!(page, %{}, actor: ctx.admin)
    deliver()
    serve(shows(page))
    {_, withdrawn} = look(last_check(page))

    lv = trail!(ctx.conn, page)

    result = words(lv, withdrawn.id, "result")
    assert result =~ "In progress"
    assert result =~ "The page still showed the withdrawn document."
    assert words(lv, withdrawn.id, "expected") =~ "The page answers 404 or 410"
    assert words(lv, withdrawn.id, "elapsed") =~ "—"
    assert words(lv, withdrawn.id, "page") =~ page.slug

    result = words(lv, published.id, "result")
    assert result =~ "Change seen"
    assert result =~ "The page showed what was expected."
    assert result =~ "(HTTP 200)"
    assert words(lv, published.id, "elapsed") =~ "at most"

    assert words(lv, published.id, "expected") =~
             Calendar.strftime(published.expected_revision, "%Y-%m-%d %H:%M:%S")

    # The endpoint's own URL stays masked, as on the rest of the trail.
    refute render(lv) =~ ctx.endpoint.url
  end

  test "whether it is in progress is settled_at's to say, not the state's", ctx do
    page = draft!(ctx.admin)
    now = DateTime.utc_now()

    open = seed!(page, %{state: :acknowledged, acknowledged_at: now, next_look_at: now})
    ended = seed!(page, %{state: :acknowledged, acknowledged_at: now, settled_at: now})
    untold = seed!(page, %{state: :waiting, settled_at: now})
    lv = trail!(ctx.conn, page)

    assert words(lv, open.id, "result") =~ "In progress"

    for check <- [ended, untold] do
      result = words(lv, check.id, "result")
      assert result =~ "Ended without an answer"
      refute result =~ "In progress"
    end

    assert words(lv, untold.id, "result") =~ "never known whether the endpoint answered"
    assert words(lv, ended.id, "result") =~ "no look at the page was finished"
  end

  test "what the address last showed is told apart from the result", ctx do
    page = verified_page!(ctx.admin)
    CMS.unpublish_page!(page, %{}, actor: ctx.admin)
    deliver()
    serve({404, ""})
    {_, check} = look(last_check(page))
    {:ok, check} = look(age_looks(check))
    assert %{state: :verified, last_evidence: :not_shown} = check

    lv = trail!(ctx.conn, page)
    assert words(lv, check.id, "result") =~ "Change seen"

    assert lv |> element("#readback-#{check.id} [data-role=address]") |> render() =~
             "About the address, not this result"

    assert %{"outcome" => "verified", "address_last_showed" => "not_shown"} =
             ctx.conn |> export(page) |> json_response(200) |> get_in(["readback_checks"]) |> hd()
  end

  test "an item with no check says so, and where one is set up", ctx do
    lv = trail!(ctx.conn, draft!(ctx.admin))
    assert has_element?(lv, "#readback-checks", "No checks for this item.")
    assert has_element?(lv, "#readback-checks a[href='/editor/webhooks']")
    refute has_element?(lv, "#readback-checks table")
  end

  test "the page shows the newest 50, and the export all of them", ctx do
    page = draft!(ctx.admin)
    for _n <- 1..52, do: seed!(page, %{state: :superseded, settled_at: DateTime.utc_now()})

    lv = trail!(ctx.conn, page)

    rows =
      lv |> render() |> LazyHTML.from_fragment() |> LazyHTML.query("#readback-checks tbody tr")

    assert Enum.count(rows) == 50
    assert has_element?(lv, "#readback-checks", "The newest 50 of 52 checks.")

    assert ctx.conn
           |> export(page)
           |> json_response(200)
           |> Map.fetch!("readback_checks")
           |> length() ==
             52
  end

  test "the export carries each look, and nothing of the page or its address's secrets", ctx do
    page = page!(ctx.admin)
    deliver()

    serve(fn conn ->
      conn
      |> Plug.Conn.put_resp_header("location", "https://elsewhere.example/secret-target")
      |> Plug.Conn.send_resp(302, "secret body")
    end)

    {_, check} = look(last_check(page))
    body = ctx.conn |> export(page) |> response(200)

    assert [exported] = Jason.decode!(body)["readback_checks"]

    assert %{
             "kind" => "publish",
             "event" => "page.published",
             "outcome" => "in_progress",
             "state" => "unsupported",
             "elapsed" => nil,
             "looks" => 1,
             "observations" => [%{"reason" => "redirect", "http_status" => 302, "at" => _}]
           } = exported

    assert exported["page_url"] == check.url
    assert exported["expected_revision"] == DateTime.to_iso8601(check.expected_revision)
    assert exported["acknowledged_at"] == DateTime.to_iso8601(check.acknowledged_at)
    refute body =~ "secret"
    refute body =~ ctx.endpoint.url
  end

  test "a check whose endpoint was removed is still told, by its masked address", ctx do
    page = verified_page!(ctx.admin)
    check = last_check(page)
    CMS.destroy_webhook_endpoint!(ctx.endpoint, actor: ctx.admin)

    cell = ctx.conn |> trail!(page) |> words(check.id, "page")
    assert cell =~ "deleted endpoint"
    assert cell =~ "consumer.test"
  end

  describe "refused" do
    setup ctx do
      page = verified_page!(ctx.admin)
      %{page: page, check: last_check(page)}
    end

    test "an editor, on the page and the export", ctx do
      conn = log_in(build_conn(), authed_user(:editor))
      assert {:error, {_kind, %{to: to}}} = live(conn, ~p"/editor/governance/page/#{ctx.page.id}")
      refute to =~ "governance"
      refute conn |> export(ctx.page) |> Map.fetch!(:resp_body) =~ ctx.check.id
    end

    test "a member of another site, and that site's admin", ctx do
      other = org("gov-readback")

      for role <- [:viewer, :editor, :admin] do
        user = authed_user(:viewer)

        Ash.Seed.seed!(OrgMembership, %{user_id: user.id, organization_id: other.id, role: role})

        conn = log_in(build_conn(), user)
        assert {:error, {_, %{to: _}}} = live(conn, ~p"/editor/governance/page/#{ctx.page.id}")
        refute conn |> export(ctx.page) |> Map.fetch!(:resp_body) =~ ctx.check.id

        # On their own site, with this site's id.
        host = "#{other.slug}.#{KilnCMSWeb.Tenant.base_host()}"
        refute export(%{conn | host: host}, ctx.page).resp_body =~ ctx.check.id
      end
    end
  end

  test "every outcome, state and reason has words of its own" do
    states = [:in_progress, :no_answer | ReadbackCheck.states()] -- [:waiting, :acknowledged]
    outcomes = for state <- states, do: ReadbackPanel.outcome_label(state)
    reasons = for reason <- ReadbackObservation.reasons(), do: ReadbackPanel.reason_label(reason)

    codes = Enum.map(states ++ ReadbackObservation.reasons(), &to_string/1)
    assert Enum.filter(outcomes ++ reasons, &(&1 in codes)) == []
    assert outcomes == Enum.uniq(outcomes)
    assert reasons == Enum.uniq(reasons)

    # One a later release adds is shown as it is stored, not a crash.
    unknown = %KilnCMS.Types.UnknownAtom{value: "brand_new"}
    assert ReadbackPanel.outcome_label(unknown) == "brand_new"
    assert ReadbackPanel.look_label(%{state: unknown, reason: unknown}) == "brand_new"
  end

  test "the words claim what Kiln was shown, not what readers saw", ctx do
    lv = trail!(ctx.conn, verified_page!(ctx.admin))
    panel = lv |> element("#readback-checks") |> render()
    refute panel =~ ~r/readers?\b/i
    assert panel =~ "one anonymous request from this server"
  end
end
