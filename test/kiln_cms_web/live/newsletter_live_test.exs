defmodule KilnCMSWeb.NewsletterLiveTest do
  @moduledoc """
  The newsletter console (`/editor/newsletter`) — the segment and subscriber
  half of it (#337 Phase 1).

  `newsletter_send_test.exs` covers the send gate and
  `actorless_handler_authz_test.exs` covers the refusals, both by calling
  `handle_event/3` directly. Nothing drove the page itself, so six of its eight
  events had never run: every one of them writes or deletes a row, and a
  subscriber list is the one screen here where a wrong row is somebody's inbox.

  These go through the rendered page — `render_submit`/`render_click` on the
  real form ids and buttons — because half of what is being asserted is that
  the event a button pushes is the event the module handles.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.Segment

  @password "password123456"

  setup %{conn: conn} do
    admin = authed_user(:admin)

    %{
      conn: log_in(conn, admin),
      actor: admin,
      org: KilnCMS.Accounts.default_org_id()
    }
  end

  defp authed_user(role) do
    email = "newsletter-live-#{System.unique_integer([:positive])}@example.com"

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

  defp segments(ctx), do: Newsletter.list_segments!(actor: ctx.actor, tenant: ctx.org)

  # `email` is an `Ash.CiString`, so compare it as a plain string.
  defp subscribers(ctx) do
    [actor: ctx.actor, tenant: ctx.org]
    |> Newsletter.list_subscribers!()
    |> Enum.map(&%{id: &1.id, email: to_string(&1.email), status: &1.status})
    |> Enum.sort_by(& &1.email)
  end

  defp subscriber!(ctx, email, attrs \\ %{}) do
    %{email: email}
    |> Map.merge(attrs)
    |> Newsletter.subscribe!(actor: ctx.actor, tenant: ctx.org)
  end

  # Rows in the rendered list: each has exactly one remove button.
  defp listed(view),
    do:
      view
      |> render()
      |> String.split(~s(phx-click="remove_subscriber"))
      |> length()
      |> Kernel.-(1)

  defp confirmed!(ctx) do
    ctx
    |> subscriber!("nl-confirmed-#{System.unique_integer([:positive])}@example.com")
    |> Newsletter.confirm_subscriber!(actor: ctx.actor, tenant: ctx.org)
  end

  # A membership tier and the segment billing maintains for it.
  defp tier_segment!(ctx) do
    n = System.unique_integer([:positive])

    tier =
      KilnCMS.Billing.create_tier!(
        %{
          name: "Supporters #{n}",
          slug: "supporters-#{n}",
          audience: hd(KilnCMS.CMS.Audiences.gated()),
          provider_price_id: "price_#{n}"
        },
        actor: ctx.actor,
        tenant: ctx.org
      )

    Enum.find(segments(ctx), &(&1.tier_id == tier.id))
  end

  describe "segments" do
    test "a submitted segment is created and listed", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#segment-form", segment: %{name: "Weekly readers", slug: "weekly"})
        |> render_submit()

      assert html =~ "Segment created."
      assert html =~ "Weekly readers"
      assert [%Segment{name: "Weekly readers", slug: "weekly"}] = segments(ctx)
    end

    test "a segment with no name is refused, and nothing is written", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#segment-form", segment: %{name: "", slug: ""})
        |> render_submit()

      refute html =~ "Segment created."
      assert segments(ctx) == []
    end

    test "a second segment on the same slug is refused, keeping the first", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      form = fn -> form(view, "#segment-form", segment: %{name: "Readers", slug: "readers"}) end

      render_submit(form.())
      html = render_submit(form.())

      # Uniqueness is the database's, so it is reported on submit — the change
      # event does not know about it.
      assert html =~ "has already been taken"
      assert [%Segment{name: "Readers"}] = segments(ctx)
    end

    test "delete removes the segment", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      view |> form("#segment-form", segment: %{name: "Gone", slug: "gone"}) |> render_submit()

      # Found by its accessible name (#3577): the button is an icon alone.
      html = view |> element("button[aria-label='Delete segment Gone']") |> render_click()

      assert html =~ "Segment deleted."
      assert segments(ctx) == []
    end

    # #3577: the confirm says what deleting means, from what the code does —
    # memberships go with the segment (on_delete: :delete), subscribers stay,
    # and a campaign can no longer pick it. #3586: a campaign already queued to
    # it fails instead of going out.
    test "the delete confirm names the consequence", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      view |> form("#segment-form", segment: %{name: "Weekly", slug: "weekly"}) |> render_submit()

      button = view |> element("button[aria-label='Delete segment Weekly']") |> render()

      assert button =~
               "Delete this segment? Campaigns can no longer target it; its subscribers stay subscribed. " <>
                 "A campaign queued to it that hasn&#39;t gone out yet won&#39;t be sent."
    end

    # #3587: a tier-backed segment can't be deleted by hand, so it is not
    # offered a delete button, and says why.
    test "a tier-managed segment has no delete button, and says it follows its tier",
         %{conn: conn} = ctx do
      segment = tier_segment!(ctx)
      {:ok, view, html} = live(conn, ~p"/editor/newsletter")

      assert html =~ segment.name
      refute has_element?(view, "button[aria-label='Delete segment #{segment.name}']")

      note = view |> element("#segment-#{segment.id}-managed") |> render()
      assert note =~ "Follows its membership tier"
      assert note =~ "This segment follows its membership tier and can&#39;t be deleted here."
    end

    test "a stale page that still sends the delete is refused with the reason",
         %{conn: conn} = ctx do
      segment = tier_segment!(ctx)
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html = render_click(view, "delete_segment", %{"id" => segment.id})

      assert html =~ "This segment follows its membership tier and can&#39;t be deleted here."
      assert Enum.any?(segments(ctx), &(&1.id == segment.id))
    end

    test "deleting a segment that is already gone says so, and does not crash", %{conn: conn} do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html = render_click(view, "delete_segment", %{"id" => Ecto.UUID.generate()})

      assert html =~ "Couldn&#39;t delete that segment."
    end
  end

  describe "subscribers" do
    test "an added subscriber starts pending, not confirmed", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#subscriber-form", subscriber: %{email: "reader@example.com", name: "Reader"})
        |> render_submit()

      assert html =~ "Subscriber added (pending confirmation)."
      assert [%{email: "reader@example.com", status: :pending}] = subscribers(ctx)
      # The heading counts confirmed subscribers, and this one is not one.
      assert html =~ "(0 confirmed)"
    end

    test "an invalid address is refused, and nothing is written", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#subscriber-form", subscriber: %{email: "not-an-address", name: ""})
        |> render_submit()

      refute html =~ "Subscriber added"
      assert subscribers(ctx) == []
    end

    test "confirm moves a pending subscriber to confirmed", %{conn: conn} = ctx do
      subscriber = subscriber!(ctx, "pending@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> element("button[phx-click='confirm_subscriber'][phx-value-id='#{subscriber.id}']")
        |> render_click()

      assert html =~ "Subscriber confirmed."
      assert [%{status: :confirmed}] = subscribers(ctx)
      assert html =~ "(1 confirmed)"
    end

    test "remove deletes the subscriber", %{conn: conn} = ctx do
      subscriber = subscriber!(ctx, "leaving@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> element("button[phx-click='remove_subscriber'][phx-value-id='#{subscriber.id}']")
        |> render_click()

      assert html =~ "Subscriber removed."
      assert subscribers(ctx) == []
    end

    # #3008, #3577: the remove button is an icon alone, so it is named by the
    # address it removes, and its confirm says what removing means: the row is
    # deleted, so no more mail, and the address has to opt in again.
    test "the remove button is named by the address, and its confirm names the consequence",
         %{conn: conn} = ctx do
      subscriber = subscriber!(ctx, "named@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      button = element(view, "button[aria-label='Remove subscriber named@example.com']")

      assert render(button) =~
               "Remove this subscriber? They get no more mail and would have to sign up and confirm again."

      assert render_click(button) =~ "Subscriber removed."
      refute Enum.any?(subscribers(ctx), &(&1.id == subscriber.id))
    end

    # #3587: removing an unsubscribed row removes the opt-out itself, so its
    # confirm says the address could be mailed again.
    test "an unsubscribed row's confirm says removing it lifts the opt-out",
         %{conn: conn} = ctx do
      ctx
      |> subscriber!("opted-out@example.com")
      |> Newsletter.unsubscribe_subscriber!(actor: ctx.actor, tenant: ctx.org)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      button = view |> element("button[aria-label='Remove subscriber opted-out@example.com']")

      assert render(button) =~
               "Remove this opt-out record? This address could then be added and mailed again. " <>
                 "To keep them from being mailed, leave them unsubscribed."

      refute render(button) =~ "Remove this subscriber?"
    end

    test "an id that is not a subscriber here is refused, not obeyed", %{conn: conn} = ctx do
      subscriber = subscriber!(ctx, "kept@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      # A forged event, of the shape the buttons push. It must not remove the
      # subscriber that does exist, and must not crash the page.
      html = render_click(view, "remove_subscriber", %{"id" => Ecto.UUID.generate()})

      assert html =~ "Couldn&#39;t remove that subscriber."
      assert [%{id: id}] = subscribers(ctx)
      assert id == subscriber.id
    end

    test "confirming an id that is not a subscriber here is refused", %{conn: conn} = ctx do
      subscriber!(ctx, "still-pending@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html = render_click(view, "confirm_subscriber", %{"id" => Ecto.UUID.generate()})

      assert html =~ "Couldn&#39;t confirm that subscriber."
      assert [%{status: :pending}] = subscribers(ctx)
    end

    test "only the confirmed ones are counted in the heading", %{conn: conn} = ctx do
      subscriber!(ctx, "one@example.com")
      two = subscriber!(ctx, "two@example.com")
      Newsletter.confirm_subscriber!(two, actor: ctx.actor, tenant: ctx.org)

      {:ok, _view, html} = live(conn, ~p"/editor/newsletter")

      assert html =~ "(1 confirmed)"
    end

    # #2764: the count came from the 100-row display window, newest first, so
    # a confirmed subscriber older than the newest 100 dropped out of it.
    test "the confirmed count covers subscribers past the display window",
         %{conn: conn} = ctx do
      confirmed!(ctx)

      for n <- 1..100, do: subscriber!(ctx, "nl-window-#{n}@example.com")

      {:ok, _view, html} = live(conn, ~p"/editor/newsletter")

      assert html =~ "(1 confirmed)"
    end
  end

  # #3008: the list was the newest 100 with no way past them.
  # #2993: the row buttons follow the actions' own policies. An editor's reads
  # come back empty, so the page lists no rows for one; what can happen is an
  # admin losing the site's admin tier while the list is on screen, before their
  # session is evicted (seeded here, which skips the eviction).
  describe "subscriber buttons follow the policies" do
    setup ctx do
      subscriber!(ctx, "gated@example.com")
      user = authed_user(:viewer)

      membership =
        Ash.Seed.seed!(KilnCMS.Accounts.OrgMembership, %{
          organization_id: ctx.org,
          user_id: user.id,
          role: :admin
        })

      conn = log_in(Phoenix.ConnTest.build_conn(), user)
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      %{view: view, membership: membership}
    end

    test "a site admin is offered both", %{view: view} do
      html = render_click(view, "more_subscribers", %{})

      assert html =~ "gated@example.com"
      assert has_element?(view, "button[phx-click='remove_subscriber']")
      assert has_element?(view, "button[phx-click='confirm_subscriber']")
    end

    test "below admin, a row still on screen offers neither",
         %{view: view, membership: membership} do
      assert has_element?(view, "button[phx-click='remove_subscriber']")
      Ash.Seed.update!(membership, %{role: :editor})

      html = render_click(view, "more_subscribers", %{})

      assert html =~ "gated@example.com"
      refute has_element?(view, "button[phx-click='remove_subscriber']")
      refute has_element?(view, "button[phx-click='confirm_subscriber']")
    end
  end

  describe "searching and paging the subscriber list" do
    test "shows 50 at a time, and Load more adds the next until there are none",
         %{conn: conn} = ctx do
      for n <- 1..120, do: subscriber!(ctx, "nl-page-#{n}@example.com")

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      assert listed(view) == 50

      view |> element("#subscribers-more") |> render_click()
      assert listed(view) == 100

      view |> element("#subscribers-more") |> render_click()
      assert listed(view) == 120
      refute has_element?(view, "#subscribers-more")
    end

    test "a search finds a match older than the first page, and only matches",
         %{conn: conn} = ctx do
      subscriber!(ctx, "Needle.Reader@example.com")
      for n <- 1..60, do: subscriber!(ctx, "nl-hay-#{n}@example.com")

      {:ok, view, html} = live(conn, ~p"/editor/newsletter")
      refute html =~ "Needle.Reader@example.com"

      html = view |> form("#subscriber-search", query: "needle.READ") |> render_change()

      assert html =~ "Needle.Reader@example.com"
      assert listed(view) == 1
      refute has_element?(view, "#subscribers-more")

      # Clearing the search brings the whole list back, first page first.
      view |> form("#subscriber-search", query: "") |> render_change()
      assert listed(view) == 50
    end

    test "a search that matches nobody says so", %{conn: conn} = ctx do
      subscriber!(ctx, "someone@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      view |> form("#subscriber-search", query: "zzz") |> render_change()

      assert has_element?(view, "#subscribers-no-match", "No subscribers match “zzz”.")
      assert listed(view) == 0
    end

    test "removing a subscriber keeps the search", %{conn: conn} = ctx do
      subscriber!(ctx, "keep-a@example.com")
      gone = subscriber!(ctx, "keep-b@example.com")
      subscriber!(ctx, "other@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      view |> form("#subscriber-search", query: "keep") |> render_change()

      html =
        view |> element("button[aria-label='Remove subscriber #{gone.email}']") |> render_click()

      assert html =~ "Subscriber removed."
      assert html =~ "keep-a@example.com"
      refute html =~ "other@example.com"
      assert listed(view) == 1
    end
  end

  describe "sending from the page" do
    # `newsletter_send_test.exs` calls `handle_event("send", …)` directly, so
    # the form that pushes it, and the campaign table that shows the result,
    # had never rendered.

    # Published AND fired: `send_as_newsletter/2` mails the frozen `:web`
    # artifact, so without the drain the send is refused `:not_fired`.
    defp fired_post(ctx) do
      n = System.unique_integer([:positive])

      post =
        %{title: "Dispatch #{n}", slug: "nl-live-#{n}"}
        |> KilnCMS.CMS.create_post!(actor: ctx.actor, tenant: ctx.org)
        |> KilnCMS.CMS.publish_post!(%{}, actor: ctx.actor, tenant: ctx.org)

      KilnCMS.DataCase.drain_oban()
      post
    end

    test "with no campaigns the page says so", %{conn: conn} do
      {:ok, _view, html} = live(conn, ~p"/editor/newsletter")

      assert html =~ "No campaigns yet."
      assert html =~ "No published, public posts available to send."
    end

    test "a sent campaign is queued and appears in the history", %{conn: conn} = ctx do
      post = fired_post(ctx)
      confirmed!(ctx)
      {:ok, view, html} = live(conn, ~p"/editor/newsletter")
      # The post is offered, so the choice the operator makes is a real one.
      assert html =~ post.title

      html =
        view
        |> form("form[phx-submit='send']",
          send: %{post_id: post.id, segment_id: "", subject: "This week"}
        )
        |> render_submit()

      assert html =~ "Newsletter queued for delivery."
      # The campaign table, not just the flash: subject, segment and counters.
      assert html =~ "This week"
      assert html =~ "All"
      refute html =~ "No campaigns yet."

      assert [%{content_id: content_id}] =
               Newsletter.list_sends!(actor: ctx.actor, tenant: ctx.org)

      assert content_id == post.id
    end

    test "only published posts are offered to send", %{conn: conn} = ctx do
      published = fired_post(ctx)

      draft =
        KilnCMS.CMS.create_post!(%{title: "Still drafting", slug: "nl-draft"},
          actor: ctx.actor,
          tenant: ctx.org
        )

      {:ok, _view, html} = live(conn, ~p"/editor/newsletter")

      assert html =~ published.title
      # A draft in the picker is an unsendable choice — and worse, one an
      # operator would read as "this is ready to go out".
      refute html =~ draft.title
    end

    test "a manual re-send is allowed, and makes a second campaign", %{conn: conn} = ctx do
      post = fired_post(ctx)
      confirmed!(ctx)
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      send_it = fn ->
        view
        |> form("form[phx-submit='send']", send: %{post_id: post.id, segment_id: "", subject: ""})
        |> render_submit()
      end

      assert send_it.() =~ "Newsletter queued for delivery."
      assert send_it.() =~ "Newsletter queued for delivery."

      # The `:already_sent` dedupe is the automation identity's
      # ({rule, content, publish revision}); a person pressing Send twice is
      # taken at their word. Pinned because the opposite is the natural guess,
      # and the difference is two copies in every subscriber's inbox.
      assert [_first, _second] =
               Newsletter.list_sends!(actor: ctx.actor, tenant: ctx.org)
    end

    # #1775: an audience with nobody confirmed in it cannot be sent to.
    test "with no confirmed subscriber the Send button is disabled and says why",
         %{conn: conn} = ctx do
      post = fired_post(ctx)
      pending = subscriber!(ctx, "nl-pending-#{System.unique_integer([:positive])}@example.com")
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      assert has_element?(view, "#newsletter-send-button[disabled]")
      assert has_element?(view, "#newsletter-no-recipients", "No confirmed subscribers yet.")

      # The server refuses on its own, whatever the button says.
      html =
        view
        |> form("#newsletter-send-form", send: %{post_id: post.id, segment_id: "", subject: ""})
        |> render_submit()

      assert html =~ "the audience has no confirmed subscribers"
      assert Newsletter.list_sends!(actor: ctx.actor, tenant: ctx.org) == []

      # Confirming someone from the list enables it.
      view
      |> element("button[phx-click='confirm_subscriber'][phx-value-id='#{pending.id}']")
      |> render_click()

      refute has_element?(view, "#newsletter-send-button[disabled]")
      refute has_element?(view, "#newsletter-no-recipients")
    end

    test "picking a segment with nobody confirmed in it disables Send", %{conn: conn} = ctx do
      post = fired_post(ctx)
      confirmed!(ctx)

      segment =
        Newsletter.create_segment!(%{name: "Nobody yet", slug: "nl-empty-seg"},
          actor: ctx.actor,
          tenant: ctx.org
        )

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      refute has_element?(view, "#newsletter-send-button[disabled]")

      view
      |> form("#newsletter-send-form", send: %{post_id: post.id, segment_id: segment.id})
      |> render_change()

      assert has_element?(view, "#newsletter-send-button[disabled]")
      assert has_element?(view, "#newsletter-no-recipients", "This segment has no confirmed")

      view
      |> form("#newsletter-send-form", send: %{post_id: post.id, segment_id: ""})
      |> render_change()

      refute has_element?(view, "#newsletter-send-button[disabled]")
    end

    test "submitting with no post chosen asks for one, and records nothing",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> render_submit("send", %{
          "send" => %{"post_id" => "", "segment_id" => "", "subject" => ""}
        })

      assert html =~ "Choose a published post to send."
      assert Newsletter.list_sends!(actor: ctx.actor, tenant: ctx.org) == []
    end
  end

  # #3586/#3587: the history names who a campaign was for even after its
  # segment is gone, and says why a campaign whose segment was deleted failed.
  describe "campaign history" do
    defp segment_with_member!(ctx, name) do
      n = System.unique_integer([:positive])

      segment =
        Newsletter.create_segment!(%{name: name, slug: "nl-hist-#{n}"},
          actor: ctx.actor,
          tenant: ctx.org
        )

      member = confirmed!(ctx)

      Newsletter.add_to_segment!(%{segment_id: segment.id, subscriber_id: member.id},
        actor: ctx.actor,
        tenant: ctx.org
      )

      segment
    end

    defp queue!(ctx, post, segment) do
      {:ok, send} =
        Newsletter.send_as_newsletter(post, segment_id: segment && segment.id, actor: ctx.actor)

      send
    end

    defp fan_out(send),
      do:
        Oban.Testing.perform_job(
          Newsletter.SendWorker,
          %{"newsletter_send_id" => send.id, "org_id" => send.org_id},
          repo: KilnCMS.Repo
        )

    defp row(view, send), do: view |> element("#newsletter-send-#{send.id}") |> render()

    test "a campaign names its live segment, a deleted one, or All", %{conn: conn} = ctx do
      post = fired_post(ctx)
      live_segment = segment_with_member!(ctx, "Live readers")
      gone_segment = segment_with_member!(ctx, "Old readers")

      to_live = queue!(ctx, post, live_segment)
      to_gone = queue!(ctx, post, gone_segment)
      to_all = queue!(ctx, post, nil)

      :ok = Newsletter.destroy_segment(gone_segment, actor: ctx.actor, tenant: ctx.org)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      assert row(view, to_live) =~ "Live readers"
      refute row(view, to_live) =~ "deleted segment"
      assert row(view, to_gone) =~ "Old readers (deleted segment)"
      assert row(view, to_all) =~ "All"
      refute row(view, to_all) =~ "deleted segment"
    end

    test "a campaign failed by its deleted segment says it was not sent", %{conn: conn} = ctx do
      post = fired_post(ctx)
      segment = segment_with_member!(ctx, "Gone before fan-out")
      send = queue!(ctx, post, segment)

      :ok = Newsletter.destroy_segment(segment, actor: ctx.actor, tenant: ctx.org)
      assert {:cancel, _} = fan_out(send)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      assert has_element?(
               view,
               "#newsletter-send-#{send.id}-failure",
               "Not sent: its segment was deleted."
             )
    end

    test "deleting a segment on the page relabels its campaigns without a remount",
         %{conn: conn} = ctx do
      post = fired_post(ctx)
      segment = segment_with_member!(ctx, "Relabeled")
      send = queue!(ctx, post, segment)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")
      refute row(view, send) =~ "deleted segment"

      view |> element("button[aria-label='Delete segment Relabeled']") |> render_click()

      assert row(view, send) =~ "Relabeled (deleted segment)"
    end

    test "a campaign stopped part-way by its deleted segment says so", %{conn: conn} = ctx do
      post = fired_post(ctx)
      segment = segment_with_member!(ctx, "Gone mid fan-out")
      send = queue!(ctx, post, segment)

      # A fan-out that crashed after `mark_sending`, retried after the delete.
      {:ok, _} =
        Newsletter.mark_sending(send, %{total_recipients: 1},
          actor: Newsletter.system(),
          tenant: send.org_id
        )

      :ok = Newsletter.destroy_segment(segment, actor: ctx.actor, tenant: ctx.org)
      assert {:cancel, _} = fan_out(send)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      assert has_element?(
               view,
               "#newsletter-send-#{send.id}-failure",
               "Stopped part-way: its segment was deleted."
             )
    end

    test "a sent campaign shows no failure line", %{conn: conn} = ctx do
      post = fired_post(ctx)
      segment = segment_with_member!(ctx, "Still here")
      send = queue!(ctx, post, segment)
      assert :ok = fan_out(send)

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      refute has_element?(view, "#newsletter-send-#{send.id}-failure")
    end

    # #3366: recipients who left or were suppressed after the fan-out.
    test "a campaign shows how many recipients it skipped", %{conn: conn} = ctx do
      post = fired_post(ctx)
      _member = confirmed!(ctx)
      send = queue!(ctx, post, nil)

      for _ <- 1..2 do
        Newsletter.record_skipped!(send, actor: Newsletter.system(), tenant: send.org_id)
      end

      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      assert has_element?(view, "th", "Skipped")
      assert has_element?(view, "#newsletter-send-#{send.id}-skipped", ~r/^\s*2\s*$/)
    end
  end

  describe "validation as you type" do
    test "a missing name is reported on change, and nothing is written", %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#segment-form", segment: %{name: "", slug: "readers"})
        |> render_change()

      assert html =~ "is required"
      # Changing the form must not write: only the submit does.
      assert segments(ctx) == []
    end

    test "a bad subscriber address is reported on change, and nothing is written",
         %{conn: conn} = ctx do
      {:ok, view, _html} = live(conn, ~p"/editor/newsletter")

      html =
        view
        |> form("#subscriber-form", subscriber: %{email: "nope", name: ""})
        |> render_change()

      assert html =~ "is not a valid email address"
      assert subscribers(ctx) == []
    end
  end
end
