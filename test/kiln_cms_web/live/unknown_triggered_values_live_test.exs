defmodule KilnCMSWeb.UnknownTriggeredValuesLiveTest do
  @moduledoc """
  The screens and exports that show an atom column of an AshOban-triggered
  resource, with a value a newer release wrote in it (#3508, parts B and C). Each
  renders, shows the stored text where it shows the column, and offers nothing
  that would act on a status it doesn't know.
  """
  # async: false — referrer attribution and the branding cache are global.
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.CMS
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  @moduletag :capture_log
  @password "password123456"

  setup %{conn: conn} do
    admin = admin()

    conn =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)

    %{conn: conn, admin: admin, org_id: Accounts.default_org_id()}
  end

  defp admin do
    email = "utvl-#{uniq()}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: :admin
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

  defp uniq, do: System.unique_integer([:positive])
  defp unknown, do: NewerReleaseRows.unknown()
  defp set!(row, table, column), do: NewerReleaseRows.triggered_column!(table, row.id, column)
  defp seed!(resource, attrs, org_id), do: Ash.Seed.seed!(resource, attrs, tenant: org_id)

  test "a form's Entries show the stored status and challenge, with no re-mark", ctx do
    form = CMS.create_form!(%{name: "Contact", slug: "utvl-#{uniq()}"}, actor: ctx.admin)

    entry = fn ->
      CMS.create_form_submission!(%{form_id: form.id, data: %{"m" => "Hi"}},
        actor: KilnCMS.Forms.system(),
        tenant: ctx.org_id
      )
    end

    [held, plain] = [entry.(), entry.()]
    set!(held, "form_submissions", "status")
    set!(plain, "form_submissions", "challenge")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/forms/#{form.id}")
    lv |> element(~s(#form-builder-tabs button[phx-value-tab="entries"])) |> render_click()

    row = fn id -> ~s{li:has(#submission-#{id})} end
    assert has_element?(lv, row.(held.id) <> " span", unknown())
    assert has_element?(lv, row.(plain.id) <> " span[title='#{unknown()}']", unknown())

    for event <- ~w(mark_submission_spam mark_submission_reviewed toggle_select) do
      refute has_element?(lv, ~s([phx-click="#{event}"][phx-value-id="#{held.id}"]))
      assert has_element?(lv, ~s([phx-click="#{event}"][phx-value-id="#{plain.id}"]))
    end

    # A bulk action, or an event sent past the missing button, leaves it.
    render_click(lv, "select_all_visible")
    render_click(lv, "bulk_mark_spam")
    render_click(lv, "mark_submission_reviewed", %{"id" => held.id})

    assert NewerReleaseRows.stored_row("form_submissions", held.id)["status"] == unknown()
    assert NewerReleaseRows.stored_row("form_submissions", plain.id)["status"] == "spam"

    csv = ctx.conn |> get(~p"/editor/forms/#{form.id}/entries/export.csv") |> response(200)
    assert length(String.split(csv, unknown())) == 3
  end

  test "Webhooks shows the stored status and no Redeliver", ctx do
    endpoint =
      seed!(
        CMS.WebhookEndpoint,
        %{
          url: "https://hooks.test/#{uniq()}",
          secret_encrypted: KilnCMS.Keys.Vault.encrypt("s3cret-s3cret-s3cret"),
          events: ["page.published"],
          active: true
        },
        ctx.org_id
      )

    delivery = fn ->
      seed!(
        CMS.WebhookDelivery,
        %{endpoint_id: endpoint.id, event: "page.published", payload: %{}, status: :failed},
        ctx.org_id
      )
    end

    [row, failed] = [delivery.(), delivery.()]
    set!(row, "webhook_deliveries", "status")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/webhooks")
    html = render_async(lv, 2_000)
    assert html =~ unknown()
    refute has_element?(lv, ~s([phx-click="redeliver"][phx-value-id="#{row.id}"]))
    assert has_element?(lv, ~s([phx-click="redeliver"][phx-value-id="#{failed.id}"]))

    # An event sent past the missing button (a page rendered before the status
    # changed) queues nothing.
    assert render_click(lv, "redeliver", %{"id" => row.id}) =~ "redeliver that webhook."
    assert is_nil(NewerReleaseRows.stored_row("webhook_deliveries", row.id)["redelivered_at"])
    assert length(CMS.list_webhook_deliveries!(tenant: ctx.org_id, authorize?: false)) == 2
  end

  test "Releases lists a release in an unknown state, and offers nothing that moves it", ctx do
    page = CMS.create_page!(%{title: "Held", slug: "utvl-#{uniq()}"}, actor: ctx.admin)

    [held, open] =
      for name <- ~w(held open),
          do: CMS.create_release!(%{name: "#{name}-#{uniq()}"}, actor: ctx.admin)

    CMS.add_release_item!(
      %{release_id: held.id, content_type: "page", content_id: page.id, action: :publish},
      actor: ctx.admin
    )

    set!(held, "content_releases", "state")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/releases")
    assert has_element?(lv, "tr", held.name)
    assert has_element?(lv, "tr", unknown())

    for view <- ~w(published closed) do
      {:ok, _lv, html} = live(ctx.conn, ~p"/editor/releases?#{[view: view]}")
      refute html =~ held.name
    end

    {:ok, lv, html} = live(ctx.conn, ~p"/editor/releases/#{held.id}")
    {:ok, open_lv, _html} = live(ctx.conn, ~p"/editor/releases/#{open.id}")
    assert html =~ unknown()

    for event <- ~w(archive delete), do: assert(has_element?(open_lv, ~s([phx-click="#{event}"])))

    for event <- ~w(archive delete publish_now unschedule roll_back reopen abandon remove_item) do
      refute has_element?(lv, ~s([phx-click="#{event}"])), event
    end

    # Events sent past the missing buttons change nothing.
    for event <- ~w(archive delete publish_now unschedule roll_back reopen abandon),
        do: render_click(lv, event)

    assert NewerReleaseRows.stored_row("content_releases", held.id)["state"] == unknown()

    # The record's own editor, which names the release holding it.
    assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor/content/page/#{page.id}")
  end

  test "the list and the editor show an unknown expiry action as stored; the calendar loads",
       ctx do
    soon = DateTime.add(DateTime.utc_now(), 3600)
    page = CMS.create_page!(%{title: "Embargo", slug: "utvl-#{uniq()}"}, actor: ctx.admin)
    page = Ash.Seed.update!(page, %{state: :published, unpublish_at: soon})
    set!(page, "pages", "expiry_action")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor")
    assert has_element?(lv, "#page-#{page.id} span:has(> #unpublish-page-#{page.id})", unknown())

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/content/page/#{page.id}")
    assert has_element?(lv, "span:has(> #scheduled-unpublish-badge)", unknown())

    assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor/calendar")
  end

  test "Federation shows the stored activity type and state", ctx do
    row =
      seed!(
        KilnCMS.Federation.Delivery,
        %{inbox_uri: "https://remote.example/inbox", activity_type: :create, activity: %{}},
        ctx.org_id
      )

    set!(row, "federation_deliveries", "activity_type")
    set!(row, "federation_deliveries", "state")

    {:ok, _lv, html} = live(ctx.conn, ~p"/editor/federation")
    assert length(String.split(html, unknown())) == 3
  end

  test "the governance trail and its exports show the stored purge and delivery status", ctx do
    Req.Test.stub(KilnCMS.Webhooks, &Plug.Conn.send_resp(&1, 200, "{}"))
    CMS.create_webhook_endpoint!(%{url: "https://good.test/hook"}, actor: ctx.admin)
    post = CMS.create_post!(%{title: "Advice", slug: "utvl-#{uniq()}"}, actor: ctx.admin)
    CMS.publish_post!(post, %{}, actor: ctx.admin)

    [record] = KilnCMS.Propagation.for_document("post", post.id, ctx.org_id)
    [delivery] = record.deliveries
    set!(record, "propagations", "cdn_status")
    set!(delivery, "webhook_deliveries", "status")

    path = "/editor/governance/post/#{post.id}"
    {:ok, lv, _html} = live(ctx.conn, path)
    assert has_element?(lv, "#transition-2 [data-role=cdn]", unknown())
    assert has_element?(lv, "#transition-2 [data-role=endpoints]", unknown())

    json = ctx.conn |> get(path <> "/export.json") |> response(200)
    assert length(String.split(json, unknown())) == 3
    csv = ctx.conn |> get(path <> "/export.csv") |> response(200)
    assert length(String.split(csv, unknown())) == 3

    # A record of an unknown kind belongs to no transition this release shows.
    set!(record, "propagations", "kind")
    {:ok, lv, _html} = live(ctx.conn, path)
    assert has_element?(lv, "#transition-2 [data-role=no-propagation]")
  end

  describe "Branding" do
    setup ctx do
      on_exit(fn -> KilnCMS.Cache.bust_branding(ctx.org_id) end)
      row = CMS.save_site_branding!(%{theme: :editorial}, actor: ctx.admin, tenant: ctx.org_id)
      set!(row, "site_branding", "theme")
      KilnCMS.Cache.bust_branding(ctx.org_id)
      :ok
    end

    defp branding(ctx),
      do: hd(CMS.list_site_branding!(authorize?: false, tenant: ctx.org_id))

    # Without the stored value among the options, the browser would post the
    # first preset, and saving anything else would replace the theme.
    test "offers the stored theme, selected, and saving something else keeps it", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/branding")
      assert has_element?(lv, ~s(#branding-form option[value="#{unknown()}"][selected]))

      lv |> form("#branding-form", branding: %{site_name: "Acme"}) |> render_change()
      assert has_element?(lv, ~s(#branding-form option[value="#{unknown()}"][selected]))
      lv |> form("#branding-form", branding: %{site_name: "Acme"}) |> render_submit()

      assert %{site_name: "Acme", theme: %UnknownAtom{}} = row = branding(ctx)
      assert row.theme.value == unknown()
    end

    test "choosing a known theme replaces it", ctx do
      {:ok, lv, _html} = live(ctx.conn, ~p"/editor/branding")
      lv |> form("#branding-form", branding: %{theme: "studio"}) |> render_submit()
      assert branding(ctx).theme == :studio
    end

    test "the public site renders in the standard theme", ctx do
      page = CMS.create_page!(%{title: "Hello", slug: "utvl-#{uniq()}"}, actor: ctx.admin)
      CMS.publish_page!(page, %{}, actor: ctx.admin)
      html = build_conn() |> get("/#{page.slug}") |> html_response(200)
      assert html =~ ~s(data-public-theme="standard")
    end
  end

  test "Analytics renders, with the breakdown hidden", ctx do
    previous = Application.get_env(:kiln_cms, :analytics_referrers, [])
    on_exit(fn -> Application.put_env(:kiln_cms, :analytics_referrers, previous) end)
    Application.put_env(:kiln_cms, :analytics_referrers, Keyword.put(previous, :enabled, true))

    page = CMS.create_page!(%{title: "Read", slug: "utvl-#{uniq()}"}, actor: ctx.admin)
    day = Date.add(Date.utc_today(), -2)

    for source <- [:direct, :search] do
      seed!(
        KilnCMS.Analytics.ReferrerDay,
        %{content_type: "page", content_id: page.id, source: source, day: day, hits: 40},
        ctx.org_id
      )
    end
    |> List.last()
    |> set!("referrer_days", "source")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/analytics")
    refute render(lv) =~ unknown()

    csv =
      ctx.conn
      |> get("/editor/analytics/export.csv?from=#{day}&to=#{day}")
      |> response(200)

    rows = for line <- String.split(csv, "\n"), line =~ page.id, do: line
    assert length(rows) == length(KilnCMS.Analytics.referrer_sources())
    assert Enum.all?(rows, &(&1 =~ "hidden"))
  end

  test "the console and Your settings render for an account with unknown preferences", ctx do
    set!(ctx.admin, "users", "nav_preset")
    set!(ctx.admin, "users", "status_marks")

    {:ok, lv, _html} = live(ctx.conn, ~p"/editor/settings")
    assert has_element?(lv, ~s([phx-click="set_status_marks"][aria-pressed="true"]), "Words")

    assert has_element?(
             lv,
             ~s([phx-click="set_nav_preset"][phx-value-preset="everything"][aria-pressed="true"])
           )

    assert {:ok, _lv, _html} = live(ctx.conn, ~p"/editor")

    # Choosing one replaces it.
    lv
    |> element(~s([phx-click="set_status_marks"][phx-value-marks="trigrams"]))
    |> render_click()

    assert NewerReleaseRows.stored_row("users", ctx.admin.id)["status_marks"] == "trigrams"
  end
end
