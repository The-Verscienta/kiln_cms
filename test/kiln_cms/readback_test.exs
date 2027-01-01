defmodule KilnCMS.ReadbackTest do
  @moduledoc """
  Read-back checks end to end (#3951): a publish, a live edit or a withdrawal,
  the webhook, and what the consumer's page then shows.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog
  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS
  alias KilnCMS.Readback
  alias KilnCMS.Readback.{CheckWorker, Marker, OpenWorker}

  setup do
    stub_hook()
    admin = user(:admin)
    endpoint = endpoint!(admin)
    %{admin: admin, endpoint: endpoint, target: target!(endpoint, admin)}
  end

  defp jobs, do: all_enqueued(queue: :readback)

  # Look until the check settles, or fail. `after_each` gets the check.
  defp look_to_the_end(check, after_each \\ & &1) do
    Enum.reduce_while(1..20, {nil, check}, fn _n, {_result, check} ->
      case look(check) do
        {{:snooze, _}, check} -> {:cont, {:snooze, after_each.(check)}}
        {result, check} -> {:halt, {result, check}}
      end
    end)
  end

  describe "with nothing approved" do
    test "no check is opened and no request is made", ctx do
      CMS.destroy_readback_target!(ctx.target, actor: ctx.admin)
      serve({200, ""})

      page = page!(ctx.admin)
      page = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      drain_oban()

      assert checks() == []
      assert jobs() == []
      refute_received {:looked, _conn}
    end

    test "nor for a target that is switched off, or of another type", ctx do
      CMS.update_readback_target!(ctx.target, %{active: false}, actor: ctx.admin)
      target!(ctx.endpoint, ctx.admin, %{document_type: "post"})

      page!(ctx.admin)
      deliver()

      assert checks() == []
    end

    test "nor for an endpoint that was not sent the event", ctx do
      CMS.update_webhook_endpoint!(ctx.endpoint, %{events: ["page.unpublished"]},
        actor: ctx.admin
      )

      page!(ctx.admin)
      assert checks() == []
    end
  end

  describe "a publish" do
    test "waits for the 2xx, then looks, and is verified by its revision", ctx do
      page = page!(ctx.admin)

      assert [%{state: :waiting, kind: :publish, event: "page.published"} = check] = checks()
      assert check.url == "https://www.example.com/blog/#{page.slug}"
      assert check.expected_revision == page.updated_at
      assert check.comparable
      assert check.propagation_id
      assert jobs() == []

      window = schedule_window(&deliver/0, 5)

      assert [%{state: :acknowledged, acknowledged_at: %DateTime{}} = check] = checks()
      assert [%{worker: "KilnCMS.Readback.CheckWorker", scheduled_at: first}] = jobs()
      assert DateTime.to_unix(first, :microsecond) in window
      assert check.next_look_at == first

      # Keep this look early even if the test pauses after delivery.
      check = Ash.Seed.update!(check, %{next_look_at: DateTime.add(DateTime.utc_now(), 1, :hour)})

      serve(shows(page))
      assert {:ok, check} = look(check)

      assert %{state: :verified, looks: 1, seen_revision: seen, next_look_at: nil} = check
      assert seen == page.updated_at
      assert check.verified_at
      assert check.settled_at
      assert check.last_stale_at == nil
      assert [%{state: :verified, http_status: 200, queue_delay_ms: 0}] = check.observations
    end

    test "asks anonymously, for the address alone", ctx do
      page = page!(ctx.admin)
      deliver()
      serve(shows(page))
      look(last_check(page))

      assert_received {:looked, conn}
      assert conn.method == "GET"
      assert conn.host == "www.example.com"
      assert conn.request_path == "/blog/#{page.slug}"
      assert conn.query_string == ""
      assert Plug.Conn.get_req_header(conn, "user-agent") == ["KilnCMS-ReadBack"]

      for header <- ~w(cookie authorization cache-control pragma x-kiln-signature),
          do: assert(Plug.Conn.get_req_header(conn, header) == [], header)
    end

    test "is stale while the page is old, and keeps both ends of the time it took", ctx do
      page = page!(ctx.admin)
      deliver()
      old = DateTime.add(page.updated_at, -1, :hour)
      serve(shows(page, old))

      assert {{:snooze, gap}, check} = look(last_check(page))
      assert gap in 15..18
      assert %{state: :stale, settled_at: nil, seen_revision: ^old} = check
      assert check.next_look_at

      serve(shows(page))
      assert {:ok, %{state: :verified, looks: 2} = check} = look(check)
      assert check.last_stale_at == hd(check.observations).at
      assert DateTime.compare(check.verified_at, check.last_stale_at) == :gt
      assert check.seen_revision == page.updated_at
    end

    test "settles as what the last of ten looks showed", ctx do
      page = page!(ctx.admin)
      deliver()
      serve({200, "<html><head></head><body>Dose</body></html>"})

      assert {:ok, check} = look_to_the_end(last_check(page))
      assert %{state: :unsupported, looks: 10, settled_at: %DateTime{}} = check
      assert Enum.all?(check.observations, &(&1.reason == :no_marker))
      refute check.verified_at

      # A job that is still around does nothing more.
      flush_looks()
      assert {:ok, %{looks: 10}} = look(check)
      refute_received {:looked, _conn}
    end

    test "is unreachable while the page errors", ctx do
      page = page!(ctx.admin)
      deliver()
      serve({503, "down"})

      assert {{:snooze, _}, %{state: :unreachable, observations: [seen]}} =
               look(last_check(page))

      assert %{reason: :http_status, http_status: 503} = seen
    end

    test "a page that raises or drops the connection is unreachable, not a crash", ctx do
      page = page!(ctx.admin)
      deliver()
      serve(&Req.Test.transport_error(&1, :econnrefused))
      assert {{:snooze, _}, check} = look(last_check(page))
      assert %{state: :unreachable, observations: [%{reason: :connection}]} = check

      serve(&Req.Test.transport_error(&1, :timeout))
      assert {{:snooze, _}, check} = look(check)
      assert [_, %{reason: :timeout}] = check.observations
    end

    test "a redirect is not followed", ctx do
      page = page!(ctx.admin)
      deliver()

      serve(fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "https://elsewhere.test/")
        |> Plug.Conn.send_resp(302, "")
      end)

      assert {{:snooze, _}, check} = look(last_check(page))
      assert %{state: :unsupported, observations: [%{reason: :redirect}]} = check
      assert_received {:looked, %{host: "www.example.com"}}
      refute_received {:looked, _second}
    end

    test "ends when the webhook is given up on", ctx do
      stub_hook(500)
      page = page!(ctx.admin)
      deliver()

      assert %{state: :not_delivered, settled_at: %DateTime{}, acknowledged_at: nil} =
               last_check(page)

      assert jobs() == []
    end

    test "a document that is not public opens none", ctx do
      page!(ctx.admin, %{audience: :member})
      assert checks() == []
    end

    test "nor does one behind a passphrase, and locking one ends its open check", ctx do
      page!(ctx.admin, %{access_password: "shared secret"})
      assert checks() == []

      page = page!(ctx.admin)
      CMS.update_page!(page, %{access_password: "shared secret"}, actor: ctx.admin)
      assert [%{kind: :publish, state: :superseded}] = checks()
    end

    test "one whose address is too long to store has none", ctx do
      CMS.update_readback_target!(
        ctx.target,
        %{url_template: "https://e.test/" <> String.duplicate("a", 2_000) <> "/{slug}"},
        actor: ctx.admin
      )

      page!(ctx.admin, %{slug: String.duplicate("b", 200)})
      assert [%{url: nil, state: :waiting}] = checks()
    end

    test "one with no address to look at is unsupported, and nothing is asked", ctx do
      page = page!(ctx.admin)
      [check] = checks()
      check = Ash.Seed.update!(check, %{url: nil})
      deliver()
      serve(shows(page))

      assert {:ok, %{state: :unsupported, settled_at: %DateTime{}} = check} = look(check)
      assert [%{reason: :no_address}] = check.observations
      refute_received {:looked, _conn}
    end
  end

  describe "an edit of a live document" do
    test "opens a check of its own, and the one before it is superseded", ctx do
      page = page!(ctx.admin)
      deliver()
      edited = CMS.update_page!(page, %{title: "Corrected"}, actor: ctx.admin)
      deliver()

      assert [%{kind: :publish, state: :superseded}, %{kind: :update} = check] = checks()
      assert check.propagation_id == nil

      serve(shows(page))
      assert {{:snooze, _}, %{state: :stale} = check} = look(check)
      serve(shows(edited))
      assert {:ok, %{state: :verified}} = look(check)
    end

    test "expects the revision that edit stamped, not the publish's", ctx do
      page = verified_page!(ctx.admin)
      edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)

      assert DateTime.after?(edited.updated_at, page.updated_at)
      assert last_check(page).expected_revision == edited.updated_at
    end
  end

  describe "a withdrawal" do
    test "the consumer acknowledges it and keeps serving the page: stale to the end", ctx do
      page = verified_page!(ctx.admin)
      old = shows(page)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      check = last_check(page)
      assert %{kind: :withdraw, state: :acknowledged, withdrawal_condition: :gone} = check
      assert CMS.get_webhook_delivery!(check.delivery_id, authorize?: false).status == :succeeded

      serve(old)
      assert {:ok, check} = look_to_the_end(check)
      assert %{state: :stale, looks: 10, verified_at: nil} = check
      assert Enum.all?(check.observations, &(&1.reason == :still_shown))
    end

    test "the consumer answers 404 later: verified, at the second 404", ctx do
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve(shows(page))
      assert {{:snooze, _}, %{state: :stale} = check} = look(last_check(page))

      serve({404, "Not found"})
      assert {{:snooze, gap}, check} = look(check)
      assert gap >= 31
      assert %{state: :unsupported, settled_at: nil} = check
      assert List.last(check.observations).reason == :gone_once

      # Too soon after the first to count.
      assert {{:snooze, _}, %{state: :unsupported} = check} = look(check)

      stale_at = check.last_stale_at
      assert {:ok, %{state: :verified} = check} = look(age_looks(check))
      assert check.last_stale_at == stale_at
    end

    test "a 404 that comes and goes starts over", ctx do
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({404, ""})
      {_, check} = look(last_check(page))
      serve(shows(page))
      {_, check} = look(age_looks(check))
      assert check.state == :stale

      serve({404, ""})
      assert {{:snooze, _}, %{state: :unsupported}} = look(age_looks(check))
    end

    test "a first 404 at the last look gets one look more, and only one", ctx do
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve(shows(page))

      check =
        Enum.reduce(1..9, last_check(page), fn _n, check -> check |> look() |> elem(1) end)

      serve({404, ""})
      assert {{:snooze, _}, %{looks: 10, settled_at: nil} = check} = look(check)
      assert {:ok, %{looks: 11, state: :unsupported, settled_at: %DateTime{}}} = look(check)
    end

    test "a 404 proves nothing where the document was never seen", ctx do
      page = page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({404, ""})
      assert {:ok, check} = look_to_the_end(last_check(page), &age_looks/1)
      assert %{state: :unsupported, verified_at: nil} = check
      assert Enum.all?(check.observations, &(&1.reason == :address_never_seen))
    end

    test "nor where only another document was", ctx do
      verified_page!(ctx.admin)
      page = page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({404, ""})
      {_, check} = look(last_check(page))
      assert [%{reason: :address_never_seen}] = check.observations
    end

    test "nor where the page was already 404 at the last look while it was live", ctx do
      page = verified_page!(ctx.admin)
      page = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
      deliver()
      serve({404, ""})
      {_, %{state: :stale}} = look(last_check(page))

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()
      {_, check} = look(last_check(page))
      assert [%{reason: :address_never_seen}] = check.observations
    end

    test "a page that lost its marker is never verified", ctx do
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({200, "<html><body>Nothing to see</body></html>"})
      assert {:ok, check} = look_to_the_end(last_check(page), &age_looks/1)
      assert %{state: :unsupported, verified_at: nil} = check
    end

    test "with the marker agreed, the marker verifies it and a 404 does not", ctx do
      CMS.update_readback_target!(ctx.target, %{withdrawal_condition: :marker}, actor: ctx.admin)
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({404, ""})
      {_, check} = look(last_check(page))
      {_, check} = look(age_looks(check))
      assert Enum.all?(check.observations, &(&1.reason == :condition_not_agreed))

      serve({200, html(Marker.value(page.id, :withdrawn))})
      assert {:ok, %{state: :verified}} = look(check)
    end

    test "trashing a live document is one; trashing a draft is not", ctx do
      page = verified_page!(ctx.admin)
      CMS.destroy_page!(page, actor: ctx.admin)
      draft = draft!(ctx.admin)
      CMS.destroy_page!(draft, actor: ctx.admin)
      deliver()

      assert %{kind: :withdraw, event: "page.deleted", state: :acknowledged} = last_check(page)
      assert checks_of(draft) == []

      serve({404, ""})
      {_, check} = look(last_check(page))
      assert {:ok, %{state: :verified}} = look(age_looks(check))
    end

    test "looks where the page was live, not at a rename it never went live with", ctx do
      page = verified_page!(ctx.admin)
      url = last_check(page).url

      held =
        CMS.save_page_working_copy!(page, %{fields: %{"slug" => "#{page.slug}-held"}},
          actor: ctx.admin
        )

      CMS.unpublish_page!(held, %{}, actor: ctx.admin)
      assert %{kind: :withdraw, url: ^url} = last_check(page)
    end

    test "and at the live address when the caller's copy predates a rename", ctx do
      page = verified_page!(ctx.admin)
      renamed = CMS.update_page!(page, %{slug: "#{page.slug}-new"}, actor: ctx.admin)
      deliver()

      # `page` still has the old slug.
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()
      check = last_check(page)
      assert check.url == "https://www.example.com/blog/#{renamed.slug}"

      # The new address was never seen, so a 404 there proves nothing.
      serve({404, ""})
      {_, check} = look(check)
      assert [%{reason: :address_never_seen}] = check.observations
    end

    test "the same for one in the trash", ctx do
      page = verified_page!(ctx.admin)
      renamed = CMS.update_page!(page, %{slug: "#{page.slug}-new"}, actor: ctx.admin)
      CMS.destroy_page!(page, actor: ctx.admin)

      assert last_check(page).url == "https://www.example.com/blog/#{renamed.slug}"
    end

    test "nor is the old address taken for the live one when no edit was announced", ctx do
      # The one case no later check gives away: the endpoint does not hear about
      # edits, so the newest check of the document is of its old address.
      CMS.update_webhook_endpoint!(
        ctx.endpoint,
        %{events: ["page.published", "page.unpublished"]},
        actor: ctx.admin
      )

      page = verified_page!(ctx.admin)
      CMS.update_page!(page, %{slug: "#{page.slug}-new"}, actor: ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      serve({404, ""})
      {_, check} = look(last_check(page))
      assert {{:snooze, _}, %{state: :unsupported} = check} = look(age_looks(check))
      assert Enum.all?(check.observations, &(&1.reason == :address_never_seen))
    end

    test "with a held draft, from a copy that predates the rename", ctx do
      page = verified_page!(ctx.admin)
      renamed = CMS.update_page!(page, %{slug: "#{page.slug}-new"}, actor: ctx.admin)

      CMS.save_page_working_copy!(renamed, %{fields: %{"slug" => "#{page.slug}-held"}},
        actor: ctx.admin
      )

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      assert last_check(page).url == "https://www.example.com/blog/#{renamed.slug}"
    end

    test "of a document that was not public opens none", ctx do
      page = page!(ctx.admin, %{audience: :member})
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      assert checks() == []
    end
  end

  describe "which transition is current" do
    test "a check overtaken before its look asks nothing", ctx do
      page = page!(ctx.admin)
      deliver()
      serve(shows(page))
      [check] = checks()

      # Behind read-back's back: no event, so nothing superseded it.
      Ash.Seed.update!(page, %{state: :draft})

      assert {:ok, %{state: :superseded, looks: 0}} = look(check)
      refute_received {:looked, _conn}
    end

    test "nor does one whose document moves while the page is being fetched", ctx do
      page = verified_page!(ctx.admin)
      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()
      serve({404, ""})
      {_, check} = look(last_check(page))
      check = age_looks(check)

      serve(fn conn ->
        Ash.Seed.update!(CMS.get_page!(page.id, authorize?: false), %{state: :published})
        Plug.Conn.send_resp(conn, 404, "")
      end)

      assert {:ok, %{state: :superseded, verified_at: nil, looks: 1}} = look(check)
    end

    test "a republish supersedes the withdrawal", ctx do
      page = verified_page!(ctx.admin)
      draft = CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      CMS.publish_page!(draft, %{}, actor: ctx.admin)
      deliver()

      assert [:verified, :superseded, :acknowledged] = Enum.map(checks(), & &1.state)
    end

    test "events that arrive late are recorded as superseded, and touch nothing", ctx do
      page = page!(ctx.admin)
      edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
      [_published, current] = checks()

      late = transition(page, :publish)
      Readback.open("page.published", late, page.org_id, [delivery!(ctx)], nil)

      assert reload(current).state == :waiting
      assert [late] = checks() |> Enum.reject(&(&1.id == current.id)) |> Enum.take(-1)
      assert late.state == :superseded

      # A withdrawal that was undone since, the same.
      Readback.open(
        "page.unpublished",
        transition(edited, :withdraw),
        page.org_id,
        [delivery!(ctx)],
        nil
      )

      assert reload(current).state == :waiting
      assert %{kind: :withdraw, state: :superseded} = List.last(checks())
      assert edited.state == :published
    end

    test "a withdrawal is current whatever the clock said when it was written", ctx do
      page = verified_page!(ctx.admin)
      [published] = checks()
      Ash.Seed.update!(published, %{expected_revision: ~U[2999-01-01 00:00:00.000000Z]})

      CMS.unpublish_page!(page, %{}, actor: ctx.admin)
      deliver()

      assert %{kind: :withdraw, state: :acknowledged} = check = last_check(page)
      assert {:current, nil} = Readback.currency(check)
    end

    test "a revision no newer than one already recorded is never verified", ctx do
      page = verified_page!(ctx.admin)

      Ash.Seed.update!(last_check(page), %{
        seen_revision: ~U[2999-01-01 00:00:00.000000Z]
      })

      edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
      deliver()
      check = last_check(page)
      refute check.comparable

      serve(shows(edited))
      assert {{:snooze, _}, %{state: :unsupported} = check} = look(check)
      assert [%{reason: :ambiguous_revision}] = check.observations
    end

    test "a revision an earlier check already saw is not ambiguous for being its own", ctx do
      page = page!(ctx.admin)
      deliver()

      # Written before its event is dispatched, and the page is already ahead.
      second = seed_revision(page, DateTime.add(page.updated_at, 1, :second))
      serve(shows(second))
      assert {:ok, %{state: :verified, seen_revision: seen}} = look(last_check(page))
      assert seen == second.updated_at

      delivery = delivery!(ctx)
      Readback.open("page.updated", transition(second, :update), page.org_id, [delivery], nil)
      Readback.acknowledged(delivery, DateTime.utc_now())

      check = Enum.find(checks(), &(&1.delivery_id == delivery.id))
      assert check.comparable
      assert {:ok, %{state: :verified}} = look(check)
    end

    test "one seen in the same millisecond, but not the same, is ambiguous", ctx do
      page = page!(ctx.admin)
      [first] = checks_of(page)
      revision = %{DateTime.add(first.expected_revision, 1, :second) | microsecond: {123_456, 6}}
      Ash.Seed.update!(first, %{seen_revision: %{revision | microsecond: {123_000, 6}}})

      delivery = delivery!(ctx)
      transition = page |> seed_revision(revision) |> transition(:update)
      Readback.open("page.updated", transition, page.org_id, [delivery], nil)

      refute Enum.find(checks_of(page), &(&1.delivery_id == delivery.id)).comparable
    end

    test "a clock stepped back onto a recorded revision, or before one, is ambiguous", ctx do
      for {seen, stepped_to} <- [{nil, 0}, {0, 0}, {10, 9}, {10, 0}] do
        page = page!(ctx.admin)
        [first] = checks_of(page)
        at = &DateTime.add(first.expected_revision, &1, :second)
        if seen, do: Ash.Seed.update!(first, %{seen_revision: at.(seen)})

        # (Seeding the value it has already would stamp it with the time.)
        page = if stepped_to == 0, do: page, else: seed_revision(page, at.(stepped_to))
        delivery = delivery!(ctx)
        Readback.open("page.updated", transition(page, :update), page.org_id, [delivery], nil)

        check = Enum.find(checks_of(page), &(&1.delivery_id == delivery.id))
        refute check.comparable, inspect({seen, stepped_to})
      end
    end

    test "a target switched off, re-pointed or removed is asked nothing more", ctx do
      for change <- [
            &CMS.update_readback_target!(&1, %{active: false}, actor: ctx.admin),
            &CMS.update_readback_target!(&1, %{url_template: "https://new.test/{slug}"},
              actor: ctx.admin
            ),
            &CMS.destroy_readback_target!(&1, actor: ctx.admin)
          ] do
        endpoint = endpoint!(ctx.admin)
        target = target!(endpoint, ctx.admin)
        page = page!(ctx.admin)
        deliver()
        serve(shows(page))
        check = Enum.find(checks_of(page), &(&1.target_id == target.id))

        change.(target)

        assert {:ok, %{state: :superseded, looks: 0}} = look(check)
        refute_received {:looked, _conn}
      end
    end

    test "an answer that comes back to a check settled meanwhile is dropped", ctx do
      page = page!(ctx.admin)
      deliver()
      check = last_check(page)

      serve(fn conn ->
        CMS.supersede_readback_check!(reload(check), %{}, Readback.opts(check.org_id))
        {200, body} = shows(page)
        Plug.Conn.send_resp(conn, 200, body)
      end)

      assert {:ok, %{state: :superseded, looks: 0, verified_at: nil}} = look(check)
    end
  end

  describe "opening" do
    test "a delivery that finished before its check existed still counts", ctx do
      page = page!(ctx.admin)
      delivered = delivery!(ctx, %{status: :succeeded, delivered_at: DateTime.utc_now()})
      failed = delivery!(ctx, %{status: :failed})

      for delivery <- [delivered, failed],
          do: Readback.open("page.published", transition(page), page.org_id, [delivery], nil)

      by_delivery = Map.new(checks(), &{&1.delivery_id, &1.state})
      # The second opening superseded the first, after it was acknowledged.
      assert by_delivery[delivered.id] == :superseded
      assert by_delivery[failed.id] == :not_delivered
      assert [_job] = jobs()
    end

    test "twice for one delivery opens one check, and one look", ctx do
      page = page!(ctx.admin)
      deliver()
      [check] = checks()
      delivery = CMS.get_webhook_delivery!(check.delivery_id, authorize?: false)

      Readback.open("page.published", transition(page), page.org_id, [delivery], nil)
      Readback.acknowledged(delivery, DateTime.utc_now())

      assert [%{state: :acknowledged}] = checks()
      assert [_job] = jobs()
    end

    test "inside somebody else's transaction it waits in a job, which rolls back with it",
         ctx do
      page = page!(ctx.admin)
      [check] = checks()
      Ash.Seed.update!(check, %{state: :superseded, settled_at: DateTime.utc_now()})
      delivery = delivery!(ctx)

      open = fn ->
        Readback.open("page.published", transition(page), page.org_id, [delivery], nil)
      end

      KilnCMS.Repo.transaction(fn ->
        open.()
        assert [_job] = all_enqueued(worker: OpenWorker)
        KilnCMS.Repo.rollback(:undone)
      end)

      assert all_enqueued(worker: OpenWorker) == []
      assert length(checks()) == 1

      KilnCMS.Repo.transaction(open)
      assert [%{args: args}] = all_enqueued(worker: OpenWorker)
      assert :ok = perform_job(OpenWorker, args)
      assert :ok = perform_job(OpenWorker, args)

      assert [_first, %{state: :waiting} = opened] = checks()
      assert opened.delivery_id == delivery.id
      assert opened.expected_revision == page.updated_at
      assert opened.url == check.url
    end

    test "a failure is logged and stays out of the publish", ctx do
      page = page!(ctx.admin)
      # A kind the table refuses: the insert raises.
      broken = %{transition(page) | kind: :nonsense}

      log =
        capture_log(fn ->
          assert Readback.open("page.published", broken, page.org_id, [delivery!(ctx)], nil) ==
                   :ok

          assert Readback.acknowledged(%{id: "not-an-id", org_id: page.org_id}, nil) == :ok
        end)

      assert log =~ "opened no check"
      assert log =~ "its check was not told"
    end

    test "spreads the first looks of a batch", ctx do
      for _n <- 1..4, do: page!(ctx.admin)
      deliver()

      gaps = jobs() |> Enum.map(& &1.scheduled_at) |> Enum.sort(DateTime)
      assert length(gaps) == 4
      assert DateTime.diff(List.last(gaps), hd(gaps)) >= 4
    end

    test "a re-fire opens none", ctx do
      page = page!(ctx.admin)
      [_check] = checks()
      KilnCMS.CMS.Changes.NotifyWebhooks.notify(page, "updated", [])
      assert [_check] = checks()
    end
  end

  describe "the worker" do
    test "a pruned check is nothing to do" do
      assert :ok =
               perform_job(CheckWorker, %{
                 check_id: Ecto.UUID.generate(),
                 org_id: KilnCMS.Accounts.default_org_id()
               })
    end

    test "its looks span about two hours" do
      assert CheckWorker.looks() == 10
      assert Enum.sum(CheckWorker.gaps()) in 6_000..9_000
    end

    test "records how late a look was", ctx do
      page = page!(ctx.admin)
      deliver()

      check =
        Ash.Seed.update!(last_check(page), %{
          next_look_at: DateTime.add(DateTime.utc_now(), -90, :second)
        })

      serve(shows(page))
      assert {:ok, %{observations: [%{queue_delay_ms: late}]}} = look(check)
      assert late in 90_000..DateTime.diff(DateTime.utc_now(), check.next_look_at, :millisecond)
    end
  end

  describe "the nightly prune" do
    setup ctx do
      page!(ctx.admin)
      [base] = checks()
      days = CMS.ReadbackCheck.retention_days()

      # `n` places it among the others, the smallest first, all past retention.
      seed = fn n, attrs ->
        at = DateTime.add(DateTime.utc_now(), -(days + 100 - n), :day)

        Ash.Seed.seed!(
          CMS.ReadbackCheck,
          base
          |> Map.take([
            :org_id,
            :endpoint_id,
            :target_id,
            :document_type,
            :event,
            :kind,
            :url,
            :url_template,
            :expected_revision
          ])
          |> Map.merge(%{
            document_id: ctx[:document_id] || base.document_id,
            transitioned_at: at,
            settled_at: at,
            state: :superseded
          })
          |> Map.merge(attrs)
        )
      end

      %{base: base, seed: seed}
    end

    # The rows of `seeded` left after the first night, and after more.
    defp nights(seeded) do
      for nights <- [1, 2] do
        for _night <- 1..nights do
          AshOban.schedule_and_run_triggers(CMS.ReadbackCheck,
            drain_queues?: true,
            with_recursion: true,
            with_scheduled: true
          )
        end

        left = MapSet.new(checks(), & &1.id)
        for {name, check} <- seeded, check.id in left, do: name
      end
    end

    test "keeps the newest sighting of each document, and what is recent", ctx do
      seen = %{state: :verified, last_evidence: :shown}

      seeded = [
        first: ctx.seed.(1, seen),
        gone: ctx.seed.(2, %{state: :stale, last_evidence: :not_shown}),
        last: ctx.seed.(3, seen),
        other_document: ctx.seed.(1, Map.put(seen, :document_id, Ecto.UUID.generate())),
        no_target: ctx.seed.(4, Map.put(seen, :target_id, nil)),
        never_seen: ctx.seed.(5, %{document_id: Ecto.UUID.generate(), last_evidence: :not_shown}),
        recent: ctx.base
      ]

      assert nights(seeded) == List.duplicate([:last, :other_document, :recent], 2)
    end

    test "never leaves a sighting without what contradicts it", ctx do
      seeded = [
        seen: ctx.seed.(1, %{state: :verified, last_evidence: :shown}),
        gone: ctx.seed.(2, %{state: :stale, last_evidence: :not_shown}),
        unseen: ctx.seed.(3, %{})
      ]

      # The sighting goes first; then there is nothing left to contradict.
      [first, later] = nights(seeded)
      assert first in [[:gone, :unseen], [:gone], [:unseen], []]
      assert later == []
    end

    @tag document_id: "22222222-2222-4222-8222-222222222222"
    test "keeps the newest check at each address the document moved to since", ctx do
      seeded = [
        seen: ctx.seed.(1, %{state: :verified, last_evidence: :shown}),
        moved: ctx.seed.(2, %{url: "https://www.example.com/blog/elsewhere"}),
        moved_again: ctx.seed.(3, %{url: "https://www.example.com/blog/elsewhere"}),
        back: ctx.seed.(4, %{}),
        back_again: ctx.seed.(5, %{})
      ]

      assert nights(seeded) == List.duplicate([:seen, :moved_again, :back_again], 2)
    end

    @tag document_id: "22222222-2222-4222-8222-222222222222"
    test "no address counts as one address", ctx do
      seeded = [
        seen: ctx.seed.(1, %{state: :verified, last_evidence: :shown}),
        unknown: ctx.seed.(2, %{url: nil}),
        unknown_again: ctx.seed.(3, %{url: nil}),
        known: ctx.seed.(4, %{})
      ]

      assert nights(seeded) == List.duplicate([:seen, :unknown_again, :known], 2)
    end

    test "a withdrawal still being looked at does not cost it the sighting", ctx do
      seeded = [
        seen: ctx.seed.(1, %{state: :verified, last_evidence: :shown}),
        withdrawn:
          ctx.seed.(2, %{
            kind: :withdraw,
            state: :unsupported,
            last_evidence: :not_shown,
            settled_at: nil
          })
      ]

      assert nights(seeded) == List.duplicate([:seen, :withdrawn], 2)
    end
  end

  # Two openings of one document at the same moment, on two processes: `inside`
  # runs whole after the outer one has read the document's checks and before it
  # writes its own.
  describe "two changes dispatched at the same moment" do
    setup ctx do
      page = page!(ctx.admin)
      first = seed_revision(page, DateTime.add(page.updated_at, 1, :second))
      second = seed_revision(first, DateTime.add(page.updated_at, 2, :second))
      %{page: page, first: first, second: second}
    end

    defp open_edit(page, deliveries) do
      Readback.open("page.updated", transition(page, :update), page.org_id, deliveries, nil)
      deliveries
    end

    defp interleave(outer, inside) do
      on_next_open(inside)
      outer.()
    end

    defp open_deliveries(page),
      do: for(check <- checks_of(page), is_nil(check.settled_at), do: check.delivery_id)

    test "leave one open check, the newer, when that one wrote last", ctx do
      older = fn -> open_edit(ctx.first, [delivery!(ctx)]) end
      [newer] = interleave(fn -> open_edit(ctx.second, [delivery!(ctx)]) end, older)
      assert open_deliveries(ctx.page) == [newer.id]
    end

    test "and when the older one did", ctx do
      newer = [delivery!(ctx)]

      interleave(fn -> open_edit(ctx.first, [delivery!(ctx)]) end, fn ->
        open_edit(ctx.second, newer)
      end)

      assert open_deliveries(ctx.page) == Enum.map(newer, & &1.id)
    end

    test "the older one makes no look that could be ignored later", ctx do
      [older] =
        interleave(fn -> open_edit(ctx.first, [delivery!(ctx)]) end, fn ->
          open_edit(ctx.second, [delivery!(ctx)])
        end)

      Readback.acknowledged(older, DateTime.utc_now())
      check = Enum.find(checks(), &(&1.delivery_id == older.id))
      assert %{state: :superseded, acknowledged_at: nil} = check

      serve({404, ""})
      assert {:ok, %{looks: 0, last_evidence: nil}} = look(check)
      refute_received {:looked, _conn}
    end

    test "each consumer keeps its check of the newer", ctx do
      other = endpoint!(ctx.admin, %{url: "https://second.test/hook"})
      target!(other, ctx.admin)
      both = fn -> [delivery!(ctx), delivery!(ctx, %{endpoint_id: other.id})] end
      newer = both.()

      interleave(fn -> open_edit(ctx.first, both.()) end, fn -> open_edit(ctx.second, newer) end)

      assert Enum.sort(open_deliveries(ctx.page)) == newer |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "an edit overtaken by the withdrawal leaves the withdrawal's check alone", ctx do
      interleave(fn -> open_edit(ctx.second, [delivery!(ctx)]) end, fn ->
        CMS.unpublish_page!(ctx.second, %{}, actor: ctx.admin)
      end)

      assert [%{kind: :withdraw, state: :waiting}] =
               Enum.filter(checks_of(ctx.page), &is_nil(&1.settled_at))
    end

    test "the row decides over a clock that stepped back", ctx do
      # `first` is what the document is now, and the other claims to be newer.
      seed_revision(ctx.second, ctx.first.updated_at)
      current = [delivery!(ctx)]

      interleave(fn -> open_edit(ctx.second, [delivery!(ctx)]) end, fn ->
        open_edit(ctx.first, current)
      end)

      assert open_deliveries(ctx.page) == Enum.map(current, & &1.id)
    end

    # The pass over the document's checks reads them and the document's row, one
    # after the other: these run `inside` between the two.
    test "a withdrawal between the two reads of an edit's pass keeps its check", ctx do
      between_the_reads(fn -> CMS.unpublish_page!(ctx.second, %{}, actor: ctx.admin) end)
      open_edit(ctx.second, [delivery!(ctx)])

      assert_received :between
      assert [%{kind: :withdraw, state: :waiting}] = still_open(ctx.page)
    end

    test "a republish between the two reads of a withdrawal's pass keeps its check", ctx do
      draft = Ash.Seed.update!(ctx.second, %{state: :draft})
      between_the_reads(fn -> CMS.publish_page!(draft, %{}, actor: ctx.admin) end)

      Readback.open(
        "page.unpublished",
        transition(draft, :withdraw),
        draft.org_id,
        [delivery!(ctx)],
        nil
      )

      assert_received :between
      assert [%{kind: :publish, state: :waiting}] = still_open(ctx.page)
    end

    test "an edit between the two reads of an older one's pass keeps its check", ctx do
      newer = [delivery!(ctx)]
      seed_revision(ctx.second, ctx.first.updated_at)

      between_the_reads(fn ->
        seed_revision(ctx.first, ctx.second.updated_at)
        open_edit(ctx.second, newer)
      end)

      open_edit(ctx.first, [delivery!(ctx)])
      assert_received :between
      assert open_deliveries(ctx.page) == Enum.map(newer, & &1.id)
    end
  end

  test "an older edit dispatched late does not end the check of the row as it is", ctx do
    page = page!(ctx.admin)
    # The clock stepped back between the two: the older one claims to be newer.
    older = seed_revision(page, DateTime.add(page.updated_at, 10, :second))
    current = seed_revision(older, DateTime.add(page.updated_at, 5, :second))
    [kept] = open_edit(current, [delivery!(ctx)])
    [late] = open_edit(older, [delivery!(ctx)])

    assert [%{delivery_id: id}] = still_open(page)
    assert id == kept.id
    assert %{state: :superseded} = Enum.find(checks(), &(&1.delivery_id == late.id))
  end

  defp still_open(page), do: Enum.filter(checks_of(page), &is_nil(&1.settled_at))

  # Run `fun` in this process after the first of the two reads that follow the
  # next check written, whichever of the two that is.
  defp between_the_reads(fun) do
    id = "readback-reads-#{System.unique_integer([:positive])}"
    Process.put(id, :armed)

    :ok =
      :telemetry.attach(id, [:kiln_cms, :repo, :query], &__MODULE__.run_between/4, {
        self(),
        id,
        fun
      })

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def run_between(_event, _measurements, %{query: query}, {pid, id, fun}) do
    case self() == pid && Process.get(id) do
      :armed ->
        if query =~ ~s(INSERT INTO "readback_checks"), do: Process.put(id, :written)

      :written ->
        if query =~ ~r/^SELECT.* FROM "(pages|readback_checks)"/s do
          Process.put(id, :fired)
          fun.()
          send(pid, :between)
        end

      _not_now ->
        :ok
    end
  end

  # Run `fun` in this process when the next read-back check is about to be
  # written: after `open_now/1`'s first reads, before its own transaction.
  defp on_next_open(fun) do
    id = "readback-seam-#{System.unique_integer([:positive])}"
    Process.put(id, :armed)

    :ok =
      :telemetry.attach(id, [:ash, :cms, :create, :start], &__MODULE__.run_seam/4, {
        self(),
        id,
        fun
      })

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def run_seam(_event, _measurements, %{resource: CMS.ReadbackCheck}, {pid, id, fun}) do
    if self() == pid and Process.get(id) == :armed do
      Process.put(id, :fired)
      fun.()
    end
  end

  def run_seam(_event, _measurements, _metadata, _config), do: :ok

  defp transition(page, kind \\ :publish) do
    %{
      kind: kind,
      document_id: page.id,
      revision: page.updated_at,
      slug: to_string(page.slug),
      locale: page.locale,
      public?: true,
      folded?: false
    }
  end

  defp seed_revision(page, at), do: Ash.Seed.update!(page, %{updated_at: at})

  defp delivery!(ctx, attrs \\ %{}) do
    Ash.Seed.seed!(
      CMS.WebhookDelivery,
      Map.merge(
        %{
          endpoint_id: ctx.endpoint.id,
          org_id: ctx.endpoint.org_id,
          event: "page.published",
          payload: %{},
          status: :pending
        },
        attrs
      )
    )
  end

  defp flush_looks do
    receive do
      {:looked, _conn} -> flush_looks()
    after
      0 -> :ok
    end
  end
end
