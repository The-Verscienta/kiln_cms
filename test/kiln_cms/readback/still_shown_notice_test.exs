defmodule KilnCMS.Readback.StillShownNoticeTest do
  @moduledoc """
  Telling a site's admins that a withdrawn page was still shown (#3980): who
  hears, who does not, once per check, and when the notice stops being news.
  """
  use KilnCMS.DataCase, async: true
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.ReadbackFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.CMS
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.Link
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Readback
  alias KilnCMS.Readback.{OpenWorker, StillShownNotice, StillShownWorker, SweepWorker}
  alias KilnCMSWeb.NotificationText

  @moduletag :capture_log

  # An incoming-webhook style URL: the token in its path is the credential.
  @hook_url "https://consumer.test/hooks/T0SECRET-token-Zq9x"
  @masked_url "https://consumer.test/…/Zq9x"
  @secret_segment "T0SECRET-token"

  setup do
    stub_hook()
    admin = user(:admin)
    endpoint = endpoint!(admin, %{url: @hook_url})
    target = target!(endpoint, admin)
    %{admin: admin, endpoint: endpoint, target: target}
  end

  defp default_org, do: Accounts.default_org_id()

  defp notices(user, org_id \\ nil) do
    user
    |> Notifications.recent(org_id || default_org(), 50)
    |> Enum.filter(&(&1.event == StillShownNotice.event()))
  end

  defp unread(user), do: Enum.filter(notices(user), &is_nil(&1.read_at))

  # Every row about the document, whoever it is for.
  defp rows(document_id) do
    require Ash.Query

    Notification
    |> Ash.Query.filter(content_id == ^document_id and event == ^StillShownNotice.event())
    |> Ash.read!(authorize?: false, tenant: default_org())
  end

  # The mails since the last call, less the author's own "Published" ones.
  defp mails_to(user) do
    KilnCMS.DataCase.drain_oban()

    Enum.filter(collect([]), fn %{to: [{_name, to} | _], subject: subject} ->
      to == to_string(user.email) and not String.starts_with?(subject, "Published: ")
    end)
  end

  defp collect(acc) do
    receive do
      {:email, email} -> collect([email | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp jobs(check), do: all_enqueued(worker: StillShownWorker, args: %{check_id: check.id})

  defp tell(check) do
    perform_job(StillShownWorker, %{check_id: check.id, org_id: check.org_id})
  end

  defp withdraw!(page, admin) do
    CMS.unpublish_page!(page, %{}, actor: admin)
    deliver()
    last_check(page)
  end

  # The look that is the last whatever it shows, at a page that answers so.
  defp settle!(check, answer) do
    serve(answer)
    {:ok, check} = check |> Ash.Seed.update!(%{looks: 9}) |> look()
    assert check.settled_at
    check
  end

  # A withdrawal whose check ended with the page still there; nobody told yet.
  defp still_shown!(ctx, attrs \\ %{}) do
    page = page!(ctx.admin, attrs)
    check = page |> withdraw!(ctx.admin) |> settle!(shows(page))
    assert %{kind: :withdraw, state: :stale} = check
    {page, check}
  end

  describe "a withdrawal that ends Still shown" do
    test "tells the site's admin: a notice to the governance page, and an email", ctx do
      {page, check} = still_shown!(ctx, %{title: "Recalled dose"})
      assert [_job] = jobs(check)

      assert [mail] = mails_to(ctx.admin)
      assert [notice] = notices(ctx.admin)

      looked = Calendar.strftime(check.last_stale_at, "%Y-%m-%d %H:%M")
      governance = "/editor/governance/page/#{page.id}"

      assert %{content_type: "page", title: "Recalled dose", block_id: nil} = notice
      assert notice.content_id == page.id
      assert notice.details["check_id"] == check.id
      assert Link.editor_path(notice) == governance

      # In the past tense, with the time: the row outlives what it says.
      assert NotificationText.headline(notice) == "A withdrawn page was still shown"
      assert NotificationText.excerpt(notice) == notice.excerpt
      assert notice.excerpt =~ "still showed it when Kiln last looked, on #{looked} UTC"
      assert notice.excerpt =~ @masked_url

      assert mail.subject =~ "A withdrawn page was still shown on"
      assert mail.html_body =~ governance
      assert mail.html_body =~ looked
      assert mail.html_body =~ @masked_url

      # What was withdrawn may be the title itself, so no mail carries it.
      refute mail.subject =~ "Recalled dose"
      refute mail.html_body =~ "Recalled dose"

      # The endpoint's URL is a credential (ADR 0028).
      refute inspect(notice) =~ @secret_segment
      refute mail.html_body =~ @secret_segment
    end

    test "says so once per check, not once per look, however often the job runs", ctx do
      page = page!(ctx.admin)
      check = withdraw!(page, ctx.admin)
      serve(shows(page))

      # Not the last look: the check goes on, and nobody is told.
      assert {{:snooze, _}, %{state: :stale, settled_at: nil}} = look(check)
      assert jobs(check) == []

      check = settle!(reload(check), shows(page))
      assert [_mail] = mails_to(ctx.admin)

      assert :ok = tell(check)
      assert [notice] = notices(ctx.admin)

      # Nor again once it was read.
      Notifications.mark_notification_read!(notice, actor: ctx.admin)
      assert :ok = tell(check)
      assert [%{id: id}] = notices(ctx.admin)
      assert id == notice.id
      assert mails_to(ctx.admin) == []
    end

    test "says so when the sweep expired it in that state", ctx do
      page = page!(ctx.admin)
      check = withdraw!(page, ctx.admin)
      serve(shows(page))
      {{:snooze, _}, check} = look(check)

      Ash.Seed.update!(check, %{acknowledged_at: DateTime.add(DateTime.utc_now(), -25, :hour)})
      assert :ok = perform_job(SweepWorker, %{})

      assert %{state: :stale, settled_at: %DateTime{}} = reload(check)
      assert [_mail] = mails_to(ctx.admin)
      assert [notice] = notices(ctx.admin)
      # The time of the look, not of the sweep.
      assert notice.details["looked_at"] == DateTime.to_iso8601(check.last_stale_at)
    end

    test "says so for a removed endpoint and target too: the page was seen", ctx do
      {_page, check} = still_shown!(ctx)
      CMS.destroy_webhook_endpoint!(ctx.endpoint, actor: ctx.admin)

      assert :ok = tell(check)
      assert [notice] = notices(ctx.admin)
      refute inspect(notice) =~ @secret_segment
    end

    test "at two endpoints gives two notices", ctx do
      second = endpoint!(ctx.admin, %{url: "https://second.test/hook"})
      target!(second, ctx.admin)
      page = page!(ctx.admin)
      withdraw!(page, ctx.admin)

      checks = Enum.filter(checks_of(page), &(&1.kind == :withdraw))
      assert length(checks) == 2
      for check <- checks, do: settle!(check, shows(page))

      assert length(mails_to(ctx.admin)) == 2

      assert ctx.admin |> notices() |> Enum.map(& &1.details["check_id"]) |> Enum.sort() ==
               checks |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "runs again for an admin who couldn't be judged, and tells the others once", ctx do
      {_page, check} = still_shown!(ctx)
      member = user(:viewer)

      Ash.Seed.seed!(OrgMembership, %{
        organization_id: default_org(),
        user_id: member.id,
        role: :admin
      })

      assert {:error, :not_all_told} =
               KilnCMS.Test.FailingReads.error_reads(:org_membership, fn -> tell(check) end)

      assert [_] = notices(ctx.admin)
      assert notices(member) == []

      assert :ok = tell(check)
      assert [_] = notices(ctx.admin)
      assert [_] = notices(member)

      KilnCMS.DataCase.drain_oban()
      sent = for %{to: [{_name, to}], subject: "A withdrawn" <> _} <- collect([]), do: to
      assert Enum.count(sent, &(&1 == to_string(ctx.admin.email))) == 1
      assert Enum.count(sent, &(&1 == to_string(member.email))) == 1
    end

    test "keeps the row and the mail together: a job that fails half way runs again", ctx do
      {_page, check} = still_shown!(ctx)

      row = %{
        user_id: ctx.admin.id,
        org_id: check.org_id,
        event: StillShownNotice.event(),
        content_type: "page",
        content_id: check.document_id,
        title: "Dose",
        details: %{"check_id" => check.id}
      }

      assert_raise RuntimeError, fn ->
        Notifications.record_once_per_check!(row, fn -> raise "no mail" end)
      end

      assert notices(ctx.admin) == []
      assert Notifications.record_once_per_check!(row, fn -> :ok end) == :recorded

      assert Notifications.record_once_per_check!(row, fn -> flunk("again") end) ==
               :already_recorded
    end
  end

  describe "nobody is told" do
    test "of a page that could not be reached, or could not be read", ctx do
      for {answer, state} <- [{{503, ""}, :unreachable}, {{200, "<html></html>"}, :unsupported}] do
        page = page!(ctx.admin)
        check = page |> withdraw!(ctx.admin) |> settle!(answer)
        assert check.state == state
        assert jobs(check) == []
        # Not by a job that asks anyway, either.
        assert :ok = tell(check)
      end

      assert mails_to(ctx.admin) == []
      assert notices(ctx.admin) == []
    end

    test "of a publish whose page is still the old version", ctx do
      page = page!(ctx.admin)
      deliver()
      check = page |> last_check() |> settle!({404, ""})
      assert %{kind: :publish, state: :stale} = check
      assert jobs(check) == []
      assert mails_to(ctx.admin) == []
      assert notices(ctx.admin) == []
    end

    test "when the document is live again by then", ctx do
      {page, check} = still_shown!(ctx)
      # Without an opening, as when that failed: the document alone says so.
      CMS.destroy_readback_target!(ctx.target, actor: ctx.admin)
      page = CMS.get_page!(page.id, actor: ctx.admin)
      CMS.publish_page!(page, %{}, actor: ctx.admin)

      assert :ok = tell(check)
      assert notices(ctx.admin) == []
    end

    test "when a newer check of the page is open by then", ctx do
      {page, check} = still_shown!(ctx)
      page = CMS.get_page!(page.id, actor: ctx.admin)
      page = CMS.publish_page!(page, %{}, actor: ctx.admin)
      newer = withdraw!(page, ctx.admin)
      assert newer.id != check.id and is_nil(newer.settled_at)

      assert :ok = tell(check)
      assert notices(ctx.admin) == []

      # A run that died after telling somebody, and before it saw the newer one.
      Notifications.record_once_per_check!(
        %{
          user_id: ctx.admin.id,
          org_id: check.org_id,
          event: StillShownNotice.event(),
          content_type: "page",
          content_id: page.id,
          title: "Dose",
          details: %{"check_id" => check.id}
        },
        fn -> :ok end
      )

      assert [_one] = unread(ctx.admin)
      assert :ok = tell(check)
      assert unread(ctx.admin) == []
    end
  end

  describe "who hears" do
    test "this site's member admin does; its editor and viewer do not", ctx do
      [admin, editor, viewer] =
        for role <- [:admin, :editor, :viewer] do
          person = user(:viewer)

          Ash.Seed.seed!(OrgMembership, %{
            user_id: person.id,
            organization_id: default_org(),
            role: role
          })

          person
        end

      plain_editor = user(:editor)
      {page, _check} = still_shown!(ctx)

      assert [_mail] = mails_to(admin)
      assert [_notice] = notices(admin)

      told = page.id |> rows() |> MapSet.new(& &1.user_id)
      for person <- [editor, viewer, plain_editor], do: refute(person.id in told)
    end

    test "another site's admin gets no notice and no mail", ctx do
      other = org("still-shown")
      theirs = user(:viewer)

      Ash.Seed.seed!(OrgMembership, %{
        user_id: theirs.id,
        organization_id: other.id,
        role: :admin
      })

      {page, _check} = still_shown!(ctx)

      assert mails_to(theirs) == []
      assert notices(theirs) == []
      assert notices(theirs, other.id) == []
      refute theirs.id in Enum.map(rows(page.id), & &1.user_id)
    end

    test "a check of another site is that site's news, with a link to its console", ctx do
      other = org("still-shown")
      theirs = user(:viewer)
      ours = user(:viewer)

      for {person, org_id} <- [{theirs, other.id}, {ours, default_org()}] do
        Ash.Seed.seed!(OrgMembership, %{
          user_id: person.id,
          organization_id: org_id,
          role: :admin
        })
      end

      page = CMS.create_page!(%{title: "T", slug: "t"}, actor: ctx.admin, tenant: other.id)
      now = DateTime.utc_now()

      check =
        Ash.Seed.seed!(
          CMS.ReadbackCheck,
          %{
            org_id: other.id,
            document_type: "page",
            document_id: page.id,
            event: "page.unpublished",
            kind: :withdraw,
            url_template: template(),
            expected_revision: now,
            transitioned_at: now,
            state: :stale,
            last_stale_at: now,
            settled_at: now
          },
          tenant: other.id
        )

      assert :ok = tell(check)
      assert [mail] = mails_to(theirs)
      assert mail.html_body =~ other.slug <> "."
      assert mail.html_body =~ "/editor/governance/page/#{page.id}"

      assert [notice] = notices(theirs, other.id)
      assert Link.editor_url(Map.put(notice, :org, other)) =~ other.slug <> "."
      assert notices(ours) == []
      assert notices(ours, other.id) == []

      # A job that names the wrong site finds no check.
      assert :ok = perform_job(StillShownWorker, %{check_id: check.id, org_id: default_org()})
      assert notices(ours) == []
    end

    test "an erased or held admin hears nothing; a muted one gets the bell only", ctx do
      erased = Ash.Seed.update!(user(:admin), %{anonymized_at: DateTime.utc_now()})
      muted = Ash.Seed.update!(user(:admin), %{notify_on_webhook_failure: false})

      held =
        Ash.Seed.update!(user(:admin), %{
          hashed_password: Accounts.RestoreHold.prefix() <> "20261226T000000Z"
        })

      assert Accounts.RestoreHold.held?(held)
      {page, _check} = still_shown!(ctx)

      assert mails_to(muted) == []
      assert [_notice] = notices(muted)
      told = Enum.map(rows(page.id), & &1.user_id)
      refute erased.id in told
      refute held.id in told
    end
  end

  describe "a newer check of the page" do
    test "marks the notice read when it opens", ctx do
      {page, check} = still_shown!(ctx)
      other_admin = user(:admin)
      mails_to(ctx.admin)
      assert [_one] = unread(ctx.admin)
      assert [_one] = unread(other_admin)

      page = CMS.get_page!(page.id, actor: ctx.admin)
      CMS.publish_page!(page, %{}, actor: ctx.admin)
      assert last_check(page).id != check.id

      assert unread(ctx.admin) == []
      assert unread(other_admin) == []
      assert [%{read_at: %DateTime{}}] = notices(ctx.admin)
    end

    test "marks it read when it verifies, though it was late to be told", ctx do
      {page, check} = still_shown!(ctx)
      mails_to(ctx.admin)
      page = CMS.get_page!(page.id, actor: ctx.admin)
      page = CMS.publish_page!(page, %{}, actor: ctx.admin)
      deliver()

      # Written by a job that ran beside the opening.
      [notice] = notices(ctx.admin)
      Notifications.mark_notification_unread!(notice, actor: ctx.admin)
      assert [_one] = unread(ctx.admin)

      serve(shows(page))
      assert {:ok, %{state: :verified}} = look(last_check(page))
      assert unread(ctx.admin) == []
      assert reload(check).state == :stale
    end

    test "marks it read on the second run of an opening that died before", ctx do
      {page, _check} = still_shown!(ctx)
      mails_to(ctx.admin)
      page = CMS.get_page!(page.id, actor: ctx.admin)
      page = CMS.publish_page!(page, %{}, actor: ctx.admin)
      newer = last_check(page)
      [notice] = notices(ctx.admin)
      Notifications.mark_notification_unread!(notice, actor: ctx.admin)

      assert :ok =
               perform_job(OpenWorker, %{
                 event: newer.event,
                 org_id: newer.org_id,
                 delivery_ids: [newer.delivery_id],
                 propagation_id: nil,
                 transitioned_at: newer.transitioned_at,
                 transition: %{
                   kind: "publish",
                   document_id: newer.document_id,
                   revision: newer.expected_revision,
                   slug: page.slug,
                   locale: page.locale,
                   public?: true,
                   folded?: false
                 }
               })

      assert unread(ctx.admin) == []
    end

    test "leaves another document's notice, and another endpoint's, unread", ctx do
      second = endpoint!(ctx.admin, %{url: "https://second.test/hook"})
      second_target = target!(second, ctx.admin)
      page = page!(ctx.admin)
      withdraw!(page, ctx.admin)
      for %{kind: :withdraw} = check <- checks_of(page), do: settle!(check, shows(page))
      {other_page, _check} = still_shown!(ctx)
      mails_to(ctx.admin)
      # Two of the page, one of the other.
      assert length(unread(ctx.admin)) == 3

      # From here on only the first endpoint's page is checked.
      CMS.update_readback_target!(second_target, %{active: false}, actor: ctx.admin)
      page = CMS.get_page!(page.id, actor: ctx.admin)
      CMS.publish_page!(page, %{}, actor: ctx.admin)

      left = unread(ctx.admin)
      assert length(left) == 2
      assert Enum.count(left, &(&1.content_id == other_page.id)) == 1

      assert [%{details: %{"endpoint" => "https://second.test"}}] =
               Enum.filter(left, &(&1.content_id == page.id))
    end
  end

  test "the row about a check is the notifier's to look up, and nobody else's", ctx do
    {_page, check} = still_shown!(ctx)
    assert :ok = tell(check)

    about = fn opts ->
      Notifications.notification_about_check!(
        ctx.admin.id,
        StillShownNotice.event(),
        check.document_id,
        check.id,
        [tenant: check.org_id] ++ opts
      )
    end

    assert [_row] = about.([])
    # Not even the recipient, who has their own reads.
    assert about.(actor: ctx.admin) == []
  end

  test "a read of the check that is refused fails the job, rather than reading as gone", ctx do
    {_page, check} = still_shown!(ctx)

    KilnCMS.Webhooks.with_actor(nil, fn ->
      assert_raise Ash.Error.Forbidden, fn ->
        StillShownNotice.announce(check.id, check.org_id)
      end

      # And marking read never reaches whoever settled or opened the check.
      assert :ok = StillShownNotice.resolve(check)
    end)

    refute Readback.live?(check)
  end
end
