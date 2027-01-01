defmodule KilnCMS.CMS.ReleasesTest do
  @moduledoc """
  Content releases (#500): the model's conflict rule, the authorization split
  between composing and shipping a release, and — the point of the whole feature
  — that go-live is genuinely all-or-nothing.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.CMS
  alias KilnCMS.CMS.Releases
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Types.UnknownAtom

  defp user(role, extra \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.Accounts.User,
      Map.merge(
        %{
          email: "release-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        extra
      )
    )
  end

  # Created through the real `:create` action, not seeded: a seeded row has no
  # create version, so folding its history back reconstructs nils — the version
  # machinery these tests lean on only behaves like production if the content
  # was authored like production content.
  defp n, do: System.unique_integer([:positive])

  defp page(attrs \\ %{}) do
    n = n()

    {:ok, page} =
      CMS.create_page(%{title: "Release page #{n}", slug: "release-page-#{n}"},
        authorize?: false
      )

    case Map.get(attrs, :state) do
      nil -> page
      state -> Ash.Seed.update!(page, %{state: state})
    end
  end

  # A page with an author, so a publish has someone to notify.
  defp authored_page(author) do
    n = n()

    {:ok, page} =
      CMS.create_page(%{title: "Authored page #{n}", slug: "authored-page-#{n}"},
        actor: author,
        authorize?: false
      )

    page
  end

  defp notifications_for(user, org_id),
    do: KilnCMS.Notifications.notifications_for_user!(user.id, authorize?: false, tenant: org_id)

  defp release(admin, attrs \\ %{}) do
    {:ok, release} =
      CMS.create_release(Map.merge(%{name: "Spring campaign"}, attrs), actor: admin)

    release
  end

  defp add(release, record, admin, action \\ :publish) do
    CMS.add_release_item(
      %{release_id: release.id, content_type: "page", content_id: record.id, action: action},
      actor: admin
    )
  end

  defp reload(release), do: CMS.get_release!(release.id, authorize?: false)
  defp reload_page(page), do: CMS.get_page!(page.id, authorize?: false)

  # Claim + run in one step, the way the console's "Publish now" and the cron
  # both do (claim, then the worker). Drains Oban so the enqueued worker runs.
  defp go_live(release, admin) do
    {:ok, claimed} = CMS.start_release(release, %{}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    {:ok, reload(claimed)}
  end

  describe "composing a release" do
    test "a record may appear in at most one open release" do
      admin = user(:admin)
      one = release(admin, %{name: "One"})
      two = release(admin, %{name: "Two"})
      p = page()

      assert {:ok, _item} = add(one, p, admin)
      assert {:error, %Ash.Error.Invalid{}} = add(two, p, admin)
    end

    test "cancelling an item frees the record for another release" do
      admin = user(:admin)
      one = release(admin, %{name: "One"})
      two = release(admin, %{name: "Two"})
      p = page()

      {:ok, item} = add(one, p, admin)
      {:ok, _} = CMS.cancel_release_item(item, %{}, actor: admin)

      assert {:ok, _} = add(two, p, admin)
    end

    test "archiving an unshipped release frees its items" do
      admin = user(:admin)
      one = release(admin, %{name: "One"})
      two = release(admin, %{name: "Two"})
      p = page()

      {:ok, _item} = add(one, p, admin)
      {:ok, _} = CMS.archive_release(one, %{}, actor: admin)

      assert {:ok, _} = add(two, p, admin)
    end

    test "a shipped release refuses new items" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      assert {:error, %Ash.Error.Invalid{}} = add(published, page(), admin)
    end

    test "a release that shipped cannot be deleted, only archived" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)

      assert {:error, %Ash.Error.Invalid{}} = CMS.destroy_release(published, actor: admin)
      assert {:ok, _} = CMS.archive_release(published, %{}, actor: admin)
    end

    test "an unshipped release can be deleted and takes its items with it" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, item} = add(rel, page(), admin)

      assert :ok = CMS.destroy_release(rel, actor: admin)
      assert {:error, _} = CMS.get_release_item(item.id, authorize?: false)
    end

    test "a content_id that resolves to nothing is refused at add time, not go-live" do
      # Without this, a stale/bogus id sits :pending until go-live, where
      # `Releases.apply_all/4` rolls back the WHOLE release on the first
      # `fetch_record` miss — taking every other admin-approved item down with
      # it. Refusing here is the whole fix.
      admin = user(:admin)
      rel = release(admin)
      good = page()

      assert {:ok, _} = add(rel, good, admin)

      assert {:error, %Ash.Error.Invalid{} = error} =
               CMS.add_release_item(
                 %{
                   release_id: rel.id,
                   content_type: "page",
                   content_id: Ash.UUID.generate(),
                   action: :publish
                 },
                 actor: admin
               )

      assert Exception.message(error) =~ "does not resolve to an existing record"

      # The good item's slot must not have been consumed by the failed add.
      assert [_] = CMS.list_release_items_with_status!(rel.id, :pending, authorize?: false)
    end
  end

  describe "size cap" do
    setup do
      previous = Application.get_env(:kiln_cms, Releases, [])
      Application.put_env(:kiln_cms, Releases, Keyword.put(previous, :max_items, 2))
      on_exit(fn -> Application.put_env(:kiln_cms, Releases, previous) end)
      :ok
    end

    test "a full release refuses further items" do
      admin = user(:admin)
      rel = release(admin)

      assert {:ok, _} = add(rel, page(), admin)
      assert {:ok, _} = add(rel, page(), admin)

      assert {:error, %Ash.Error.Invalid{} = error} = add(rel, page(), admin)
      assert Exception.message(error) =~ "full"

      assert 2 =
               rel.id
               |> CMS.list_release_items_with_status!(:pending, authorize?: false)
               |> length()
    end

    test "removing an item frees a slot" do
      admin = user(:admin)
      rel = release(admin)

      {:ok, item} = add(rel, page(), admin)
      {:ok, _} = add(rel, page(), admin)
      assert {:error, %Ash.Error.Invalid{}} = add(rel, page(), admin)

      {:ok, _} = CMS.cancel_release_item(item, %{}, actor: admin)
      assert {:ok, _} = add(rel, page(), admin)
    end

    test "the cap counts only pending items, so a shipped release doesn't block a new one" do
      admin = user(:admin)
      shipped = release(admin, %{name: "Shipped"})
      {:ok, _} = add(shipped, page(), admin)
      {:ok, _} = add(shipped, page(), admin)
      {:ok, published} = go_live(shipped, admin)
      assert published.state == :published

      # Its items are :applied now, not :pending — a fresh release starts empty.
      fresh = release(admin, %{name: "Fresh"})
      assert {:ok, _} = add(fresh, page(), admin)
      assert {:ok, _} = add(fresh, page(), admin)
    end

    test "the count runs inside the add's transaction, after any add that committed (#3073)" do
      # The SQL sandbox runs this test on one connection inside one
      # transaction, so it shows that the count happens inside the add's own
      # transaction, after an add that committed in between. It cannot show a
      # second add WAITING on the release lock: nothing ever waits on a single
      # connection. `KilnCMS.CMS.ReleaseCapRaceTest` shows that, outside the
      # sandbox.
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      late = page()

      # Fires once, after the outer add was built and before its transaction:
      # a count at build time saw 1 of 2 and let it through.
      on_action_start(:create, KilnCMS.CMS.ReleaseItem, :add, fn ->
        {:ok, _} = add(rel, page(), admin)
      end)

      assert {:error, %Ash.Error.Invalid{} = error} = add(rel, late, admin)
      assert Exception.message(error) =~ "full"
      assert length(pending_on(rel)) == 2
    end

    test "an add locks its release FOR UPDATE before it counts; a cancel locks FOR SHARE" do
      admin = user(:admin)
      rel = release(admin)

      {{:ok, item}, add_sql} = sql_of(fn -> add(rel, page(), admin) end)

      lock_at = Enum.find_index(add_sql, &release_lock?(&1, "FOR UPDATE OF"))
      count_at = Enum.find_index(add_sql, &pending_count?/1)

      assert lock_at,
             "no content_releases SELECT ... FOR UPDATE OF in:\n#{Enum.join(add_sql, "\n")}"

      assert count_at, "no release_items count in:\n#{Enum.join(add_sql, "\n")}"
      assert lock_at < count_at
      refute Enum.any?(add_sql, &release_lock?(&1, "FOR SHARE"))

      {{:ok, _}, cancel_sql} =
        sql_of(fn -> CMS.cancel_release_item(item, %{}, actor: admin) end)

      assert Enum.any?(cancel_sql, &release_lock?(&1, "FOR SHARE"))
      refute Enum.any?(cancel_sql, &release_lock?(&1, "FOR UPDATE"))
    end

    test "the cap and the transaction timeout are configurable" do
      assert Releases.max_items() == 2

      Application.put_env(:kiln_cms, Releases, max_items: 7, transaction_timeout_ms: 1_000)
      assert Releases.max_items() == 7
      assert Releases.transaction_timeout_ms() == 1_000
    end
  end

  describe "authorization" do
    test "editors compose releases but may not ship them" do
      editor = user(:editor)
      rel = release(editor, %{name: "Editor's plan"})
      assert rel.creator_id == editor.id

      assert {:ok, _} = add(rel, page(), editor)

      # Publishing content is an admin approval step; a release must not be a
      # way around it.
      assert {:error, %Ash.Error.Forbidden{}} = CMS.start_release(rel, %{}, actor: editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.schedule_release(rel, %{scheduled_at: DateTime.utc_now()}, actor: editor)
    end

    test "a type-scoped editor cannot smuggle out-of-scope content into a release" do
      # Granular RBAC (#332). The preview link renders every pending item's full
      # unpublished body to whoever holds it, so "add to release" has to enforce
      # the same type scope every other content write does — otherwise it is a
      # read of content this editor is explicitly denied.
      admin = user(:admin)
      scoped = user(:editor, %{editable_types: ["post"], readable_types: ["post"]})
      rel = release(admin)
      page = page()

      assert {:error, %Ash.Error.Invalid{}} = add(rel, page, scoped)
      assert [] = CMS.list_release_items_for!(rel.id, authorize?: false)

      # ...and the same editor CAN add a type they hold.
      {:ok, post} =
        CMS.create_post(%{title: "In scope", slug: "in-scope-#{n()}"}, authorize?: false)

      assert {:ok, _} =
               CMS.add_release_item(
                 %{release_id: rel.id, content_type: "post", content_id: post.id},
                 actor: scoped
               )
    end

    test "a release cannot be created already scheduled" do
      # `:schedule` is admin-only precisely so an editor can't arrange for the
      # cron to publish on their behalf. Accepting `scheduled_at` on `:create`
      # would have handed that straight back.
      editor = user(:editor)

      assert {:error, %Ash.Error.Invalid{}} =
               CMS.create_release(%{name: "Sneaky", scheduled_at: DateTime.utc_now()},
                 actor: editor
               )

      {:ok, rel} = CMS.create_release(%{name: "Honest"}, actor: editor)
      assert rel.state == :open
      assert is_nil(rel.scheduled_at)
    end

    test "an editor may not archive or delete a release an admin committed" do
      admin = user(:admin)
      editor = user(:editor)

      scheduled = release(admin, %{name: "Scheduled"})
      {:ok, _} = add(scheduled, page(), admin)

      {:ok, scheduled} =
        CMS.schedule_release(scheduled, %{scheduled_at: DateTime.utc_now()}, actor: admin)

      # Archiving would cancel the launch; deleting would remove it outright.
      assert {:error, %Ash.Error.Forbidden{}} = CMS.archive_release(scheduled, %{}, actor: editor)
      assert {:error, %Ash.Error.Forbidden{}} = CMS.destroy_release(scheduled, actor: editor)

      shipped = release(admin, %{name: "Shipped"})
      {:ok, _} = add(shipped, page(), admin)
      {:ok, shipped} = go_live(shipped, admin)

      # Archiving is one-way, so this would permanently destroy the rollback.
      assert {:error, %Ash.Error.Forbidden{}} = CMS.archive_release(shipped, %{}, actor: editor)
      assert {:ok, _} = CMS.archive_release(shipped, %{}, actor: admin)
    end

    test "the system mark_* writes are unreachable even for an admin" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      # Claim it, so the state machine would ALLOW the transition and the policy
      # is what actually refuses.
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)

      # No blanket admin bypass: a human stamping a release `:published` that
      # never published would make the console lie about the site, and
      # `mark_applied` would let one rewrite what rollback restores.
      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.mark_release_published(claimed, %{}, actor: admin)

      KilnCMS.DataCase.drain_oban()
    end

    test "viewers see nothing and can compose nothing" do
      admin = user(:admin)
      viewer = user(:viewer)
      _rel = release(admin)

      # Read policies filter rather than raise, so a viewer sees an empty list —
      # never another site's or role's release names.
      assert {:ok, []} = CMS.list_releases(actor: viewer)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.create_release(%{name: "Sneaky"}, actor: viewer)
    end
  end

  describe "atomic go-live" do
    test "every item publishes and the release records who shipped it" do
      admin = user(:admin)
      rel = release(admin)
      a = page()
      b = page()
      {:ok, _} = add(rel, a, admin)
      {:ok, _} = add(rel, b, admin)

      {:ok, published} = go_live(rel, admin)

      assert published.state == :published
      assert published.published_at
      assert published.triggered_by_id == admin.id
      assert reload_page(a).state == :published
      assert reload_page(b).state == :published

      assert [_, _] = CMS.list_release_items_with_status!(rel.id, :applied, authorize?: false)
    end

    test "one bad item leaves NOTHING live and names the item that broke" do
      admin = user(:admin)
      rel = release(admin)
      good = page()
      # Archived content cannot transition to published — a real, unfixable-by-
      # retry failure.
      bad = page(%{state: :archived})

      {:ok, _} = add(rel, good, admin)
      {:ok, bad_item} = add(rel, bad, admin)

      {:ok, failed} = go_live(rel, admin)

      assert failed.state == :failed
      assert failed.failed_item_id == bad_item.id
      assert failed.failure_reason =~ "archived"

      # The whole point: the good item did NOT go live.
      assert reload_page(good).state == :draft
      assert reload_page(bad).state == :archived

      # And every item is still pending, so a retry after the fix re-runs them.
      assert [_, _] = CMS.list_release_items_with_status!(rel.id, :pending, authorize?: false)
    end

    test "a failed go-live rolls back the webhook deliveries it queued" do
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{url: "https://example.com/hook", events: ["page.published"], active: true},
          actor: admin
        )

      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, _} = add(rel, page(%{state: :archived}), admin)

      {:ok, failed} = go_live(rel, admin)
      assert failed.state == :failed

      # Nothing published, so nothing may have been recorded for delivery — the
      # ledger row and its Oban job are DB writes inside the same transaction.
      assert [] = CMS.recent_webhook_deliveries!(authorize?: false)
    end

    # Read-back checks (#3951) open after the release commits, or not at all.
    test "a failed go-live opens no read-back check, and a successful one does" do
      admin = user(:admin)
      KilnCMS.ReadbackFixtures.stub_hook()
      endpoint = KilnCMS.ReadbackFixtures.endpoint!(admin)
      KilnCMS.ReadbackFixtures.target!(endpoint, admin)

      rel = release(admin, %{name: "Fails"})
      {:ok, _} = add(rel, page(), admin)
      {:ok, _} = add(rel, page(%{state: :archived}), admin)
      {:ok, failed} = go_live(rel, admin)
      assert failed.state == :failed
      assert CMS.list_readback_checks!(authorize?: false) == []

      KilnCMS.ReadbackFixtures.serve({200, ""})
      rel = release(admin, %{name: "Ships"})
      shipped = page()
      {:ok, _} = add(rel, shipped, admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      checks = CMS.list_readback_checks!(authorize?: false)
      assert length(checks) == 2
      assert Enum.all?(checks, &(&1.kind == :publish and not is_nil(&1.acknowledged_at)))
      check = Enum.find(checks, &(&1.document_id == shipped.id))
      assert check.expected_revision == reload_page(shipped).updated_at
    end

    # An item's `after_transaction` hooks run inside the release's transaction,
    # before it commits. Its broadcasts and notifications wait for the commit
    # (`KilnCMS.AfterCommit`), so a release that rolls back tells no one.
    test "a failed go-live broadcasts and notifies nothing about the items it rolled back" do
      admin = user(:admin)
      author = user(:editor)
      rel = release(admin)
      good = authored_page(author)
      {:ok, _} = add(rel, good, admin)
      {:ok, _} = add(rel, page(%{state: :archived}), admin)

      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        KilnCMS.CMS.Changes.BroadcastCalendar.topic(good.org_id)
      )

      Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMS.Notifications.topic(author.id))

      {:ok, failed} = go_live(rel, admin)
      assert failed.state == :failed

      good_id = good.id
      refute_received {:calendar_changed, ^good_id}
      refute_received :notifications_changed
      assert [] = notifications_for(author, good.org_id)
    end

    test "a go-live that commits still broadcasts and notifies, once it has" do
      admin = user(:admin)
      author = user(:editor)
      rel = release(admin)
      good = authored_page(author)
      {:ok, _} = add(rel, good, admin)

      Phoenix.PubSub.subscribe(
        KilnCMS.PubSub,
        KilnCMS.CMS.Changes.BroadcastCalendar.topic(good.org_id)
      )

      Phoenix.PubSub.subscribe(KilnCMS.PubSub, KilnCMS.Notifications.topic(author.id))

      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      good_id = good.id
      assert_received {:calendar_changed, ^good_id}
      assert_received :notifications_changed
      assert [%{event: :published}] = notifications_for(author, good.org_id)
    end

    test "an item whose change is already true is skipped, not failed" do
      admin = user(:admin)
      rel = release(admin)
      already = page()
      other = page()

      {:ok, skipped_item} = add(rel, already, admin)
      {:ok, _} = add(rel, other, admin)

      # Somebody publishes it by hand before the release fires.
      {:ok, _} = CMS.publish_page(already, %{}, actor: admin)

      {:ok, published} = go_live(rel, admin)

      assert published.state == :published
      assert CMS.get_release_item!(skipped_item.id, authorize?: false).status == :skipped
      assert reload_page(other).state == :published
    end

    test "readiness reports what would happen without changing anything" do
      admin = user(:admin)
      rel = release(admin)
      ok_page = page()
      bad_page = page(%{state: :archived})
      {:ok, _} = add(rel, ok_page, admin)
      {:ok, _} = add(rel, bad_page, admin)

      results = rel |> Releases.readiness() |> Enum.map(fn {item, class} -> {item.id, class} end)

      assert Enum.any?(results, fn {_id, class} -> class == :apply end)
      assert Enum.any?(results, fn {_id, class} -> match?({:error, _}, class) end)
      assert reload_page(ok_page).state == :draft
    end

    # `triggered_by` is attribution, not authority: the go-live's writes run
    # as the system, so a restore that brings back a claimed release (its job
    # included) whose admin is held now still ships it, attributed to them.
    test "a release triggered by an admin held after a restore still goes live" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)

      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)

      Ash.Seed.update!(admin, %{
        hashed_password: KilnCMS.Accounts.RestoreHold.sentinel(DateTime.utc_now())
      })

      KilnCMS.DataCase.drain_oban()

      published = reload(claimed)
      assert published.state == :published
      assert published.triggered_by_id == admin.id
      assert reload_page(p).state == :published
    end

    test "a scheduled release goes live on the minute cron" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)

      {:ok, scheduled} =
        CMS.schedule_release(rel, %{scheduled_at: DateTime.add(DateTime.utc_now(), -60)},
          actor: admin
        )

      assert scheduled.state == :scheduled

      AshOban.schedule_and_run_triggers(KilnCMS.CMS.ContentRelease)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :published
      assert reload_page(p).state == :published
    end
  end

  describe "claiming a release" do
    test "a second claim from a stale struct is refused, not duplicated" do
      # The console page an admin has had open since 08:59 still says
      # `:scheduled` after the 09:00 cron claimed the release. Without a
      # compare-and-swap on the UPDATE itself, "Publish now" at 09:00:05 would
      # validate against that stale struct and ship the bundle a second time.
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/once",
            events: ["release.published"],
            active: true
          },
          actor: admin
        )

      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)

      assert {:ok, _claimed} = CMS.start_release(rel, %{}, actor: admin)
      assert {:error, _stale} = CMS.start_release(rel, %{}, actor: admin)

      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :published
      # One go-live, so exactly one release.published, not two.
      assert 1 =
               CMS.recent_webhook_deliveries!(authorize?: false)
               |> Enum.count(&(&1.event == "release.published"))
    end

    test "publishing an already-published release is a no-op, not a second run" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)

      assert {:error, {:unexpected_state, :published}} = Releases.publish(published)
      assert reload(rel).published_at == published.published_at
    end

    test "a stuck claim can be released and the release retried" do
      # `:publishing` means "a worker owns this". A worker that died leaves
      # nobody to say otherwise: without `:abandon` the release is wedged
      # forever AND its items keep reserving their content against every other
      # release, with no UI able to free them.
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)

      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)
      assert claimed.state == :publishing

      # Nothing else moves a release out of :publishing.
      assert {:error, _} = CMS.archive_release(claimed, %{}, actor: admin)
      assert {:error, _} = CMS.reopen_release(claimed, %{}, actor: admin)
      assert {:error, _} = CMS.destroy_release(claimed, actor: admin)

      {:ok, abandoned} = CMS.abandon_release(claimed, %{}, actor: admin)
      assert abandoned.state == :failed
      assert abandoned.failure_reason =~ "Abandoned"

      # And the retry path works end to end.
      {:ok, reopened} = CMS.reopen_release(abandoned, %{}, actor: admin)
      {:ok, published} = go_live(reopened, admin)
      assert published.state == :published
      assert reload_page(p).state == :published
    end

    test "abandoning a rollback returns the release to published" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)

      {:ok, claimed} = CMS.start_release_rollback(published, %{}, actor: admin)
      assert claimed.state == :rolling_back

      {:ok, abandoned} = CMS.abandon_release(claimed, %{}, actor: admin)
      # The site is still live, so `:published` is what remains true of it.
      assert abandoned.state == :published

      KilnCMS.DataCase.drain_oban()
    end

    # The struct each start is handed knows of no failure, as one read before
    # it would not: a plain change to `nil` would then be dropped.
    test "a new attempt, and an abandon, never keep an earlier attempt's failure" do
      admin = user(:admin)
      past = DateTime.add(DateTime.utc_now(), -60)

      leave_failure = fn rel ->
        KilnCMS.Repo.query!(
          "UPDATE content_releases SET failure_reason = 'old', failed_item_id = $1 WHERE id = $2",
          [Ecto.UUID.bingenerate(), Ecto.UUID.dump!(rel.id)]
        )
      end

      starts = [
        open: &CMS.start_release!(&1, %{}, actor: admin),
        scheduled: fn rel ->
          rel
          |> Ash.Changeset.for_update(:start_scheduled, %{}, authorize?: false)
          |> Ash.update!()
        end,
        published: &CMS.start_release_rollback!(&1, %{}, actor: admin)
      ]

      for {state, start} <- starts do
        rel = Ash.Seed.update!(release(admin), %{state: state, scheduled_at: past})
        leave_failure.(rel)

        claimed = start.(rel)
        assert %{failure_reason: nil, failed_item_id: nil} = reload(claimed), "#{state}"

        leave_failure.(rel)
        CMS.abandon_release!(claimed, %{}, actor: admin)

        assert %{failure_reason: "Abandoned: " <> _, failed_item_id: nil} = reload(rel),
               "#{state}"
      end

      KilnCMS.DataCase.drain_oban()
    end

    test "only admins may release a stuck claim" do
      admin = user(:admin)
      editor = user(:editor)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} = CMS.abandon_release(claimed, %{}, actor: editor)
      KilnCMS.DataCase.drain_oban()
    end
  end

  defp system, do: [actor: KilnCMS.CMS.Housekeeping.system(:releases)]

  defp stale?(result),
    do:
      match?({:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}}, result)

  defp published_count do
    CMS.recent_webhook_deliveries!(authorize?: false)
    |> Enum.count(&(&1.event == "release.published"))
  end

  describe "every transition is a compare-and-swap on the row (#2745)" do
    # Each test holds a struct, moves the row out from under it by another
    # path, then hands the stale struct to the transition. The state machine
    # only judges the struct, so without the filter in the UPDATE's WHERE
    # clause each of these would write over the move.

    test "rescheduling from a stale page does not resurrect a published release" do
      # The issue's scenario: the page was loaded while the release was
      # `:scheduled`, the cron shipped it, then the admin clicked Reschedule.
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{url: "https://example.com/once-2745", events: ["release.published"], active: true},
          actor: admin
        )

      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)

      {:ok, stale} =
        CMS.schedule_release(rel, %{scheduled_at: DateTime.add(DateTime.utc_now(), -60)},
          actor: admin
        )

      AshOban.schedule_and_run_triggers(KilnCMS.CMS.ContentRelease)
      KilnCMS.DataCase.drain_oban()
      published = reload(rel)
      assert published.state == :published

      tomorrow = DateTime.add(DateTime.utc_now(), 86_400)
      assert stale?(CMS.schedule_release(stale, %{scheduled_at: tomorrow}, actor: admin))

      # Nothing for the cron to pick up again, so no second go-live.
      AshOban.schedule_and_run_triggers(KilnCMS.CMS.ContentRelease)
      KilnCMS.DataCase.drain_oban()

      after_click = reload(rel)
      assert after_click.state == :published
      assert after_click.published_at == published.published_at
      assert after_click.scheduled_at == stale.scheduled_at
      assert published_count() == 1
    end

    test "unschedule and archive from a stale page do not cancel a claimed go-live" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)

      {:ok, stale} =
        CMS.schedule_release(rel, %{scheduled_at: DateTime.add(DateTime.utc_now(), 3600)},
          actor: admin
        )

      {:ok, _claimed} = CMS.start_release(stale, %{}, actor: admin)

      assert stale?(CMS.unschedule_release(stale, %{}, actor: admin))
      assert stale?(CMS.archive_release(stale, %{}, actor: admin))
      assert reload(rel).state == :publishing

      # The worker the claim enqueued still owns the release, and finishes it.
      KilnCMS.DataCase.drain_oban()
      assert reload(rel).state == :published
      assert reload_page(p).state == :published
    end

    test "reopen from a stale struct does not undo a retry already under way" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)
      {:ok, failed} = CMS.abandon_release(claimed, %{}, actor: admin)

      {:ok, reopened} = CMS.reopen_release(failed, %{}, actor: admin)
      {:ok, _} = CMS.start_release(reopened, %{}, actor: admin)

      assert stale?(CMS.reopen_release(failed, %{}, actor: admin))
      assert reload(rel).state == :publishing

      KilnCMS.DataCase.drain_oban()
      assert reload(rel).state == :published
    end

    test "deleting from a stale page cannot take a shipped release's items with it" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, _published} = go_live(rel, admin)

      # `rel` still says `:open` with no `published_at`, so `ReleaseDeletable`
      # passes it; only the row knows it shipped.
      assert stale?(CMS.destroy_release(rel, actor: admin))
      assert reload(rel).state == :published
      assert [_item] = CMS.list_release_items_for!(rel.id, authorize?: false)
    end

    test "the worker's outcome writes do not overwrite an abandon" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)
      {:ok, _} = CMS.abandon_release(claimed, %{}, actor: admin)

      assert stale?(CMS.mark_release_published(claimed, %{}, system()))
      assert stale?(CMS.mark_release_failed(claimed, %{failure_reason: "late"}, system()))

      failed = reload(rel)
      assert failed.state == :failed
      assert failed.failure_reason =~ "Abandoned"
      assert is_nil(failed.published_at)

      KilnCMS.DataCase.drain_oban()
    end

    test "the rollback's outcome writes do not overwrite an abandon" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)
      {:ok, rolling} = CMS.start_release_rollback(published, %{}, actor: admin)
      {:ok, _} = CMS.abandon_release(rolling, %{}, actor: admin)

      assert stale?(CMS.mark_release_rolled_back(rolling, %{}, system()))

      assert stale?(
               CMS.mark_release_rollback_failed(rolling, %{failure_reason: "late"}, system())
             )

      back = reload(rel)
      assert back.state == :published
      assert is_nil(back.rolled_back_at)

      KilnCMS.DataCase.drain_oban()
    end

    test "a go-live abandoned mid-flight publishes nothing and reports the failure once" do
      # The worker's struct says `:publishing`; an admin abandons the claim
      # while it runs. Its `mark_published` misses the row, so the whole
      # go-live rolls back, and recording the failure misses too — the abandon
      # already did. That second miss is not the "stuck in a claim state" case,
      # so it is not logged as an error, and `release.failed` goes out once.
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/abandoned-2745",
            events: ["release.published", "release.failed"],
            active: true
          },
          actor: admin
        )

      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)
      {:ok, _} = CMS.abandon_release(claimed, %{}, actor: admin)

      log =
        capture_info(fn ->
          assert {:error, :abandoned} = Releases.publish(claimed)
        end)

      refute log =~ "could not record"
      # An abandon that wins is an outcome the admin asked for (#3075).
      refute log =~ "[error]"
      assert log =~ "abandoned while the worker ran"

      after_run = reload(rel)
      assert after_run.state == :failed
      assert after_run.failure_reason =~ "Abandoned"
      assert reload_page(p).state == :draft

      events = CMS.recent_webhook_deliveries!(authorize?: false) |> Enum.map(& &1.event)
      refute "release.published" in events
      assert Enum.count(events, &(&1 == "release.failed")) == 1

      # The claim's own job finds the release `:failed` and does nothing.
      KilnCMS.DataCase.drain_oban()
      assert reload(rel).state == :failed
    end
  end

  describe "the log level of an aborted go-live (#3075)" do
    alias KilnCMS.CMS.Workers.ReleaseWorker

    # The suite runs at `:warning`; the abandon is logged at info, so lower the
    # level for the capture and put it back. `async: false` is why that is safe.
    defp capture_info(fun) do
      previous = Logger.level()
      Logger.configure(level: :info)

      try do
        ExUnit.CaptureLog.capture_log([level: :info], fun)
      after
        Logger.configure(level: previous)
      end
    end

    defp job(rel, mode),
      do: %Oban.Job{args: %{"release_id" => rel.id, "org_id" => rel.org_id, "mode" => mode}}

    test "an abandon that wins a real go-live race logs no error, worker included" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)

      # The go-live reads its items after the worker loaded the release as
      # `:publishing`; the admin abandons in between.
      on_action_start(:read, KilnCMS.CMS.ReleaseItem, :for_release_with_status, fn ->
        {:ok, _} = CMS.abandon_release(claimed, %{}, actor: admin)
      end)

      log = capture_info(fn -> assert :ok = ReleaseWorker.perform(job(rel, "publish")) end)

      refute log =~ "[error]"
      assert log =~ "abandoned while the worker ran"
      assert reload(rel).state == :failed
      assert reload(rel).failure_reason =~ "Abandoned"
      assert reload_page(p).state == :draft
    end

    test "an abandon that wins a rollback logs no error either" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)
      {:ok, rolling} = CMS.start_release_rollback(published, %{}, actor: admin)

      on_action_start(:read, KilnCMS.CMS.ReleaseItem, :for_release_with_status, fn ->
        {:ok, _} = CMS.abandon_release(rolling, %{}, actor: admin)
      end)

      log = capture_info(fn -> assert :ok = ReleaseWorker.perform(job(rel, "rollback")) end)

      refute log =~ "[error]"
      assert log =~ "abandoned while the worker ran"
      assert reload(rel).state == :published
    end

    test "an abort that is not an abandon still logs at error, in the release and the worker" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      unseen = page()
      {:ok, _claimed} = CMS.start_release(rel, %{}, actor: admin)

      on_action_start(:update, KilnCMS.CMS.ReleaseItem, :mark_applied, fn ->
        Ash.Seed.seed!(KilnCMS.CMS.ReleaseItem, %{
          release_id: rel.id,
          org_id: rel.org_id,
          content_type: "page",
          content_id: unseen.id,
          action: :publish,
          status: :pending
        })
      end)

      log = capture_info(fn -> assert :ok = ReleaseWorker.perform(job(rel, "publish")) end)

      assert log =~ "[error] Release #{rel.id} go-live aborted"
      assert log =~ "[error] Release #{rel.id} go-live failed"
      refute log =~ "abandoned while the worker ran"
      assert reload(rel).state == :failed
    end
  end

  # A test seam for the #2740 window: `fun` runs in THIS process when the
  # `[:ash, :cms, kind]` span for `resource`'s `action` starts — after the
  # changeset was built (and its build-time validations ran), before the
  # action's transaction and its `before_action` hooks. Exactly once, and only
  # in this process, so no other test's write can trip it.
  defp on_action_start(kind, resource, action, fun) do
    id = "release-seam-#{System.unique_integer([:positive])}"
    Process.put(id, :armed)

    :ok =
      :telemetry.attach(
        id,
        [:ash, :cms, kind, :start],
        &__MODULE__.run_seam/4,
        {self(), id, resource, action, fun}
      )

    on_exit(fn -> :telemetry.detach(id) end)
  end

  @doc false
  def run_seam(_event, _measurements, %{resource: resource, action: action}, config)
      when elem(config, 2) == resource and elem(config, 3) == action do
    {pid, id, _resource, _action, fun} = config

    if self() == pid and Process.get(id) == :armed do
      Process.put(id, :fired)
      fun.()
    end
  end

  def run_seam(_event, _measurements, _metadata, _config), do: :ok

  defp pending_on(release),
    do: CMS.list_release_items_with_status!(release.id, :pending, authorize?: false)

  # Every SQL statement `fun` issued in this process, in order, with its result.
  defp sql_of(fun) do
    test = self()
    handler = "release-sql-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:kiln_cms, :repo, :query],
      fn _event, _measurements, meta, _config ->
        if self() == test, do: send(test, {:release_sql, meta[:query]})
      end,
      nil
    )

    result =
      try do
        fun.()
      after
        :telemetry.detach(handler)
      end

    {result, collect_sql([])}
  end

  defp collect_sql(acc) do
    receive do
      {:release_sql, sql} -> collect_sql([sql | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp release_lock?(sql, mode),
    do: sql =~ ~s(FROM "content_releases") and sql =~ mode

  defp pending_count?(sql),
    do: sql =~ ~s(FROM "release_items") and sql =~ "status" and sql =~ "release_id"

  describe "the minute cron claims only a release that is still due (#2745)" do
    # The GoLive worker reads the release, then claims it with no transaction
    # around the two. `:start` also serves "Publish now", so it accepts an
    # `:open` release; the cron's claim must instead re-check its own `where`.
    defp due(admin) do
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)

      {:ok, scheduled} =
        CMS.schedule_release(rel, %{scheduled_at: DateTime.add(DateTime.utc_now(), -60)},
          actor: admin
        )

      scheduled
    end

    defp run_go_live do
      AshOban.schedule_and_run_triggers({KilnCMS.CMS.ContentRelease, :go_live},
        drain_queues?: true,
        with_recursion: true,
        with_scheduled: true
      )
    end

    test "an unschedule between the worker's read and its claim cancels the job" do
      admin = user(:admin)
      rel = due(admin)

      on_action_start(:update, KilnCMS.CMS.ContentRelease, :start_scheduled, fn ->
        {:ok, _} = CMS.unschedule_release(reload(rel), %{}, actor: admin)
      end)

      assert %{cancelled: 1, failure: 0} = run_go_live()
      KilnCMS.DataCase.drain_oban()

      after_run = reload(rel)
      assert after_run.state == :open
      assert is_nil(after_run.scheduled_at)
      assert is_nil(after_run.published_at)
    end

    test "a reschedule to tomorrow in that window keeps the new date and ships nothing" do
      admin = user(:admin)
      rel = due(admin)
      tomorrow = DateTime.add(DateTime.utc_now(), 86_400)

      on_action_start(:update, KilnCMS.CMS.ContentRelease, :start_scheduled, fn ->
        {:ok, _} = CMS.schedule_release(reload(rel), %{scheduled_at: tomorrow}, actor: admin)
      end)

      assert %{cancelled: 1, failure: 0} = run_go_live()
      KilnCMS.DataCase.drain_oban()

      after_run = reload(rel)
      assert after_run.state == :scheduled
      assert DateTime.compare(after_run.scheduled_at, tomorrow) == :eq
      assert is_nil(after_run.published_at)
    end

    test "Publish now still claims an open release" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)

      assert {:ok, %{state: :publishing}} = CMS.start_release(rel, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()
      assert reload(rel).state == :published
    end

    test "no person may run the cron's claim, an admin included" do
      admin = user(:admin)
      rel = due(admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.start_scheduled_release(rel, %{}, actor: admin)

      assert reload(rel).state == :scheduled
    end
  end

  describe "an item write and the go-live claim serialize (#2740)" do
    test "an add whose release is claimed after the add was built is refused" do
      # The window: the add read the release as `:open`, the claim committed,
      # then the add inserted a `:pending` item the worker never saw. The check
      # now runs inside the add's transaction, under a lock on the release row.
      admin = user(:admin)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      late = page()

      on_action_start(:create, KilnCMS.CMS.ReleaseItem, :add, fn ->
        {:ok, _} = CMS.start_release(rel, %{}, actor: admin)
      end)

      assert {:error, %Ash.Error.Invalid{} = error} = add(rel, late, admin)
      assert Exception.message(error) =~ "no longer open for changes"
      assert reload(rel).state == :publishing

      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :published
      assert pending_on(rel) == []

      # Nothing stranded, so the record is free for the next release.
      assert {:ok, _} = add(release(admin, %{name: "Next"}), late, admin)
    end

    test "an item added before the claim is published by it" do
      admin = user(:admin)
      rel = release(admin)
      first = page()
      last = page()
      {:ok, _} = add(rel, first, admin)
      {:ok, _} = add(rel, last, admin)

      {:ok, published} = go_live(rel, admin)

      assert published.state == :published
      assert reload_page(last).state == :published
      assert pending_on(rel) == []
    end

    test "cancel and set_action are refused once the release is claimed" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, item} = add(rel, p, admin)

      on_action_start(:update, KilnCMS.CMS.ReleaseItem, :cancel, fn ->
        {:ok, _} = CMS.start_release(rel, %{}, actor: admin)
      end)

      assert {:error, %Ash.Error.Invalid{}} = CMS.cancel_release_item(item, %{}, actor: admin)
      # The flip reads the release under the same lock, and finds it claimed.
      assert {:error, %Ash.Error.Invalid{}} =
               CMS.set_release_item_action(item, %{action: :unpublish}, actor: admin)

      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :published
      assert reload_page(p).state == :published
      assert CMS.get_release_item!(item.id, authorize?: false).status == :applied
    end

    test "a pending item the go-live never read fails the release loudly, not silently" do
      # The backstop behind the lock: an item that is `:pending` on the release
      # when the go-live is about to mark it published was never in this run.
      # Shipping past it would strand it; the release fails as a whole instead.
      admin = user(:admin)
      rel = release(admin)
      p = page()
      unseen = page()
      {:ok, _} = add(rel, p, admin)
      {:ok, claimed} = CMS.start_release(rel, %{}, actor: admin)

      on_action_start(:update, KilnCMS.CMS.ReleaseItem, :mark_applied, fn ->
        Ash.Seed.seed!(KilnCMS.CMS.ReleaseItem, %{
          release_id: rel.id,
          org_id: rel.org_id,
          content_type: "page",
          content_id: unseen.id,
          action: :publish,
          status: :pending
        })
      end)

      ExUnit.CaptureLog.capture_log(fn ->
        assert {:error, _} = Releases.publish(claimed)
      end)

      failed = reload(rel)
      assert failed.state == :failed
      assert failed.failure_reason =~ "added after this go-live read its list"
      assert reload_page(p).state == :draft

      # The retry ships everything, and leaves nothing pending behind.
      {:ok, reopened} = CMS.reopen_release(failed, %{}, actor: admin)
      {:ok, published} = go_live(reopened, admin)
      assert published.state == :published
      assert pending_on(rel) == []
    end

    test "an item no longer pending is not applied or skipped by the worker" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, item} = add(rel, page(), admin)
      {:ok, _} = CMS.cancel_release_item(item, %{}, actor: admin)

      assert stale?(CMS.mark_release_item_applied(item, %{prior_state: :draft}, system()))
      assert stale?(CMS.mark_release_item_skipped(item, %{prior_state: :draft}, system()))
      assert CMS.get_release_item!(item.id, authorize?: false).status == :cancelled
    end

    test "a viewer's add is still refused, and writes nothing" do
      admin = user(:admin)
      viewer = user(:viewer)
      rel = release(admin)

      # Refused at build time, by the type scope: a viewer edits no type. It
      # used to come back Forbidden only because the size cap's count, then
      # also at build time, was refused to a viewer; both release lookups now
      # run inside the transaction (#2740, #3073), which a refused changeset
      # never opens.
      assert {:error, %Ash.Error.Invalid{} = error} = add(rel, page(), viewer)
      assert Exception.message(error) =~ "outside your content-type scope"
      assert pending_on(rel) == []
    end
  end

  describe "items stranded on a closed release (#3072)" do
    # A `:pending` item on a release that already went live: what a pre-1.12
    # add racing the claim left behind.
    defp stranded(admin) do
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)
      p = page()

      item =
        Ash.Seed.seed!(KilnCMS.CMS.ReleaseItem, %{
          release_id: rel.id,
          org_id: rel.org_id,
          content_type: "page",
          content_id: p.id,
          action: :publish,
          status: :pending
        })

      {published, item, p}
    end

    test "every release state is pending, closed, or the rollback claim" do
      # A new state must be placed explicitly: the stranded-item sweep
      # cancels items on closed releases only.
      all = AshStateMachine.Info.state_machine_all_states(KilnCMS.CMS.ContentRelease)

      placed =
        KilnCMS.CMS.ContentRelease.pending_states() ++
          KilnCMS.CMS.ContentRelease.closed_states() ++ [:rolling_back]

      assert Enum.sort(placed) == Enum.sort(Enum.uniq(all))
      assert length(placed) == length(Enum.uniq(placed))
    end

    test "mark_cancelled refuses an item that is no longer pending" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, item} = add(rel, page(), admin)
      {:ok, _} = go_live(rel, admin)
      assert CMS.get_release_item!(item.id, authorize?: false).status == :applied

      assert stale?(
               CMS.mark_release_item_cancelled(item, %{},
                 actor: KilnCMS.CMS.Bookkeeping.system(),
                 tenant: rel.org_id
               )
             )

      assert CMS.get_release_item!(item.id, authorize?: false).status == :applied
    end

    test "an archive goes on when the sweep frees its item mid-archive" do
      admin = user(:admin)
      {published, item, p} = stranded(admin)

      # Between the archive's read of its pending items and its own cancel,
      # the sweep cancels the item first: the archive's write misses.
      on_action_start(:update, KilnCMS.CMS.ReleaseItem, :mark_cancelled, fn ->
        send(self(), {:swept, KilnCMS.CMS.StrandedReleaseItemSweep.run(org_id: published.org_id)})
      end)

      assert {:ok, %{state: :archived}} = CMS.archive_release(published, %{}, actor: admin)
      assert_received {:swept, %{cancelled: 1, failed: 0}}

      assert reload(published).state == :archived
      assert CMS.get_release_item!(item.id, authorize?: false).status == :cancelled
      assert {:ok, _} = add(release(admin, %{name: "Next"}), p, admin)
    end
  end

  describe "release.published event" do
    test "is selectable as a webhook subscription and dispatched on go-live" do
      admin = user(:admin)

      assert "release.published" in CMS.WebhookEndpoint.events()
      assert "release.rolled_back" in CMS.WebhookEndpoint.events()

      {:ok, endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/release-hook",
            events: ["release.published"],
            active: true
          },
          actor: admin
        )

      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      deliveries = CMS.recent_webhook_deliveries!(authorize?: false)
      release_delivery = Enum.find(deliveries, &(&1.event == "release.published"))

      assert release_delivery
      assert release_delivery.endpoint_id == endpoint.id
      assert release_delivery.payload["name"] == rel.name
      assert [%{"type" => "page", "action" => "publish"}] = release_delivery.payload["items"]
    end
  end

  describe "group rollback" do
    test "restores each item's prior workflow state" do
      admin = user(:admin)
      rel = release(admin)
      fresh = page()
      reviewed = page(%{state: :in_review})

      {:ok, _} = add(rel, fresh, admin)
      {:ok, _} = add(rel, reviewed, admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :rolled_back
      assert reload_page(fresh).state == :draft
      # An unpublish always lands in :draft; rollback puts the review back.
      assert reload_page(reviewed).state == :in_review
    end

    test "an unpublish item is restored to the exact body that was live" do
      admin = user(:admin)
      live = page()
      {:ok, live} = CMS.publish_page(live, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      rel = release(admin)
      {:ok, _} = add(rel, live, admin, :unpublish)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published
      assert reload_page(live).state == :draft

      # The content drifts while it is dark.
      {:ok, _} = CMS.update_page(reload_page(live), %{title: "Drifted while dark"}, actor: admin)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      restored = reload_page(live)
      assert reload(rel).state == :rolled_back
      assert restored.state == :published
      refute restored.title == "Drifted while dark"
    end

    test "skipped items are left alone by a rollback" do
      admin = user(:admin)
      already = page()
      {:ok, _} = CMS.publish_page(already, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      rel = release(admin)
      {:ok, _} = add(rel, already, admin)
      {:ok, published} = go_live(rel, admin)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      # The release didn't put it live, so rollback must not take it down.
      assert reload_page(already).state == :published
    end

    test "a deleted item doesn't strand the rest of the group live" do
      # Without an escape for content that is simply gone, one purged page makes
      # rollback fail identically on every retry — leaving every OTHER item of
      # the release live with no way to take the group down.
      admin = user(:admin)
      rel = release(admin)
      survivor = page()
      doomed = page()
      {:ok, _} = add(rel, survivor, admin)
      {:ok, _} = add(rel, doomed, admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      :ok = CMS.destroy_page(reload_page(doomed), authorize?: false)
      :ok = CMS.purge_page(doomed, authorize?: false)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :rolled_back
      assert reload_page(survivor).state == :draft
    end

    test "an untouched record is republished without cutting a restore version" do
      admin = user(:admin)
      live = page()
      {:ok, live} = CMS.publish_page(live, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      rel = release(admin)
      {:ok, _} = add(rel, live, admin, :unpublish)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      before = CMS.list_page_versions!(authorize?: false) |> Enum.count()

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload_page(live).state == :published

      # The republish cuts one version. A needless restore would cut two —
      # and, for content whose history predates version tracking, could fail
      # outright and abort a rollback with nothing to reconstruct.
      assert CMS.list_page_versions!(authorize?: false) |> Enum.count() == before + 1
    end

    # A prior state a newer release recorded (#4083): this one can't tell
    # whether the record was live, so it guesses neither way.
    test "an item with an unknown prior state refuses the whole rollback" do
      admin = user(:admin)

      for action <- [:publish, :unpublish] do
        rel = release(admin)
        # On both sides of the held item: rollback walks them in reverse.
        first = page()
        held = page()
        last = page()

        if action == :unpublish do
          {:ok, _} = CMS.publish_page(held, %{}, actor: admin)
          KilnCMS.DataCase.drain_oban()
        end

        {:ok, _} = add(rel, first, admin)
        {:ok, item} = add(rel, reload_page(held), admin, action)
        {:ok, _} = add(rel, last, admin)
        {:ok, published} = go_live(rel, admin)
        assert published.state == :published

        NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state")
        unknown = NewerReleaseRows.unknown()

        assert CMS.get_release_item!(item.id, authorize?: false).prior_state ==
                 %UnknownAtom{value: unknown}

        before = reload_page(held)

        {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
        KilnCMS.DataCase.drain_oban()

        after_attempt = reload(rel)
        assert after_attempt.state == :published
        assert after_attempt.failed_item_id == item.id
        assert after_attempt.failure_reason =~ unknown

        assert reload_page(held).state == before.state
        assert reload_page(held).lock_version == before.lock_version
        assert reload_page(first).state == :published
        assert reload_page(last).state == :published

        assert [_, _, _] =
                 CMS.list_release_items_with_status!(rel.id, :applied, authorize?: false)

        # The refusal is about the value, not the item: with one this release
        # knows, the same rollback runs.
        known = if action == :publish, do: "draft", else: "published"
        NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state", known)

        {:ok, _} = CMS.start_release_rollback(after_attempt, %{}, actor: admin)
        KilnCMS.DataCase.drain_oban()

        assert reload(rel).state == :rolled_back
        assert to_string(reload_page(held).state) == known
        assert reload_page(first).state == :draft
        assert reload_page(last).state == :draft
      end
    end

    test "a deleted item with an unknown prior state is still recorded as undone" do
      admin = user(:admin)
      rel = release(admin)
      survivor = page()
      doomed = page()
      {:ok, _} = add(rel, survivor, admin)
      {:ok, item} = add(rel, doomed, admin)
      {:ok, published} = go_live(rel, admin)

      NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state")
      :ok = CMS.destroy_page(reload_page(doomed), authorize?: false)
      :ok = CMS.purge_page(doomed, authorize?: false)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :rolled_back
      assert CMS.get_release_item!(item.id, authorize?: false).status == :rolled_back
      assert reload_page(survivor).state == :draft
    end

    # A newer release that added a state may have added the type as well. The
    # record is there, possibly live, and this release can't see it.
    test "an item whose type does not resolve is undone only if its prior state is known" do
      admin = user(:admin)
      rel = release(admin)
      survivor = page()
      {:ok, _} = add(rel, survivor, admin)
      {:ok, item} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)

      KilnCMS.Repo.query!(
        "UPDATE release_items SET content_type = 'zz_type_of_a_newer_release' WHERE id = $1",
        [Ecto.UUID.dump!(item.id)]
      )

      NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state")
      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      refused = reload(rel)
      assert refused.state == :published
      assert refused.failure_reason =~ NewerReleaseRows.unknown()
      assert reload_page(survivor).state == :published
      assert CMS.get_release_item!(item.id, authorize?: false).status == :applied

      NewerReleaseRows.triggered_column!("release_items", item.id, "prior_state", "draft")
      {:ok, _} = CMS.start_release_rollback(refused, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :rolled_back
      assert reload_page(survivor).state == :draft
    end

    test "an item with no recorded prior state is taken down, as before" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, item} = add(rel, p, admin)
      {:ok, published} = go_live(rel, admin)

      KilnCMS.Repo.query!("UPDATE release_items SET prior_state = NULL WHERE id = $1", [
        Ecto.UUID.dump!(item.id)
      ])

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :rolled_back
      assert reload_page(p).state == :draft
    end

    test "a rollback that cannot complete leaves the release published" do
      admin = user(:admin)

      img =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "r-#{n()}.png",
          url: "/uploads/r-#{n()}.png",
          content_type: "image/png"
        })

      # Live, with an image that has no alt text.
      {:ok, live} =
        CMS.create_page(
          %{
            title: "Alt-less",
            slug: "alt-less-#{n()}",
            blocks: [%{"_type" => "image", "url" => img.url, "media_id" => img.id, "alt" => nil}]
          },
          authorize?: false
        )

      {:ok, live} = CMS.publish_page(live, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      rel = release(admin)
      {:ok, _} = add(rel, live, admin, :unpublish)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      # Rolling back has to REPUBLISH it — and now the accessibility gate is on,
      # so that publish is refused. This also exercises the Ash-rollback branch
      # of `describe_failure/2`: the failure comes from inside an Ash action, not
      # from our own classification.
      Application.put_env(:kiln_cms, :media, require_alt_text: true)
      on_exit(fn -> Application.put_env(:kiln_cms, :media, []) end)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      after_attempt = reload(rel)
      assert after_attempt.state == :published
      assert after_attempt.failure_reason =~ "alt"
      # Nothing moved, so a retry after fixing the image still works.
      assert reload_page(live).state == :draft
      assert [_] = CMS.list_release_items_with_status!(rel.id, :applied, authorize?: false)
    end

    test "a failed rollback dispatches release.failed with mode rollback" do
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/rollback-fail-hook",
            events: ["release.failed"],
            active: true
          },
          actor: admin
        )

      img =
        Ash.Seed.seed!(KilnCMS.CMS.MediaItem, %{
          filename: "rf-#{n()}.png",
          url: "/uploads/rf-#{n()}.png",
          content_type: "image/png"
        })

      {:ok, live} =
        CMS.create_page(
          %{
            title: "Alt-less rollback",
            slug: "alt-less-rb-#{n()}",
            blocks: [%{"_type" => "image", "url" => img.url, "media_id" => img.id, "alt" => nil}]
          },
          authorize?: false
        )

      {:ok, live} = CMS.publish_page(live, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      rel = release(admin)
      {:ok, _} = add(rel, live, admin, :unpublish)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      Application.put_env(:kiln_cms, :media, require_alt_text: true)
      on_exit(fn -> Application.put_env(:kiln_cms, :media, []) end)

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      assert reload(rel).state == :published

      delivery =
        CMS.recent_webhook_deliveries!(authorize?: false)
        |> Enum.find(&(&1.event == "release.failed"))

      assert delivery, "a rollback that aborts is as silent as a go-live that does"
      assert delivery.payload["mode"] == "rollback"
      assert delivery.payload["failure_reason"] =~ "alt"
      # It stays PUBLISHED — that is still what is true of the site.
      assert delivery.payload["state"] == "published"
    end

    test "only admins may roll a release back" do
      admin = user(:admin)
      editor = user(:editor)
      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, published} = go_live(rel, admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.start_release_rollback(published, %{}, actor: editor)
    end
  end

  describe "release.failed event" do
    test "a go-live that aborts is not silent" do
      admin = user(:admin)

      assert "release.failed" in CMS.WebhookEndpoint.events()

      {:ok, endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/release-failure-hook",
            events: ["release.failed"],
            active: true
          },
          actor: admin
        )

      rel = release(admin)
      good = page()
      bad = page(%{state: :archived})
      {:ok, _} = add(rel, good, admin)
      {:ok, bad_item} = add(rel, bad, admin)

      {:ok, failed} = go_live(rel, admin)
      assert failed.state == :failed

      delivery =
        CMS.recent_webhook_deliveries!(authorize?: false)
        |> Enum.find(&(&1.event == "release.failed"))

      assert delivery, "an unattended release that aborts must tell somebody"
      assert delivery.endpoint_id == endpoint.id
      assert delivery.payload["mode"] == "publish"
      assert delivery.payload["name"] == rel.name
      assert delivery.payload["failed_item_id"] == bad_item.id
      assert delivery.payload["failure_reason"] =~ "archived"
    end

    test "the abort's own dispatch survives the go-live rollback" do
      admin = user(:admin)

      {:ok, _endpoint} =
        CMS.create_webhook_endpoint(
          %{
            url: "https://example.com/release-failure-survives",
            events: ["release.published", "release.failed"],
            active: true
          },
          actor: admin
        )

      rel = release(admin)
      {:ok, _} = add(rel, page(), admin)
      {:ok, _} = add(rel, page(%{state: :archived}), admin)
      {:ok, failed} = go_live(rel, admin)
      assert failed.state == :failed

      events = CMS.recent_webhook_deliveries!(authorize?: false) |> Enum.map(& &1.event)

      # The success event was queued INSIDE the transaction and died with it;
      # the failure event is dispatched after it and must not have.
      refute "release.published" in events
      assert "release.failed" in events
    end
  end

  describe "the go-live time budget" do
    setup do
      previous = Application.get_env(:kiln_cms, Releases, [])
      on_exit(fn -> Application.put_env(:kiln_cms, Releases, previous) end)
      %{previous: previous}
    end

    test "deadline_left counts down from the configured budget", %{previous: previous} do
      Application.put_env(:kiln_cms, Releases, Keyword.put(previous, :transaction_timeout_ms, 50))

      deadline = Releases.deadline()
      assert Releases.deadline_left(deadline) <= 50
      Process.sleep(60)
      assert Releases.deadline_left(deadline) <= 0
    end

    test "an exhausted budget aborts the release and publishes NOTHING", %{previous: previous} do
      admin = user(:admin)
      rel = release(admin)
      a = page()
      b = page()
      {:ok, one} = add(rel, a, admin)
      {:ok, two} = add(rel, b, admin)

      # A 1ms budget is spent while the first item is being applied, so the
      # check before the second one trips — the same code path a 500-item
      # release exceeding two minutes takes. Which item it stops at is timing,
      # so this asserts that it names one of them, not which.
      Application.put_env(:kiln_cms, Releases, Keyword.put(previous, :transaction_timeout_ms, 1))

      {:ok, failed} = go_live(rel, admin)

      assert failed.state == :failed
      assert failed.failed_item_id in [one.id, two.id]
      assert failed.failure_reason =~ "budget"

      # The bound is real, not decorative: nothing went live.
      assert reload_page(a).state == :draft
      assert reload_page(b).state == :draft
      assert [_, _] = CMS.list_release_items_with_status!(rel.id, :pending, authorize?: false)
    end

    test "a rollback is bounded the same way, and undoes nothing when it trips",
         %{previous: previous} do
      admin = user(:admin)
      rel = release(admin)
      # Two items, so the budget is spent undoing the first and the check before
      # the second one trips — with one item the whole rollback finishes inside
      # the budget no matter how small it is.
      a = page()
      b = page()
      {:ok, _} = add(rel, a, admin)
      {:ok, _} = add(rel, b, admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published
      assert reload_page(a).state == :published
      assert reload_page(b).state == :published

      Application.put_env(:kiln_cms, Releases, Keyword.put(previous, :transaction_timeout_ms, 1))

      {:ok, _} = CMS.start_release_rollback(published, %{}, actor: admin)
      KilnCMS.DataCase.drain_oban()

      after_attempt = reload(rel)
      assert after_attempt.state == :published
      assert after_attempt.failure_reason =~ "budget"

      # All-or-nothing applies to rollback too: the item that WAS undone before
      # the budget ran out went back up with everything else.
      assert reload_page(a).state == :published
      assert reload_page(b).state == :published
      assert [_, _] = CMS.list_release_items_with_status!(rel.id, :applied, authorize?: false)
    end

    test "a generous budget is not tripped by a normal release", %{previous: previous} do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, _} = add(rel, p, admin)

      Application.put_env(
        :kiln_cms,
        Releases,
        Keyword.put(previous, :transaction_timeout_ms, :timer.minutes(2))
      )

      {:ok, published} = go_live(rel, admin)
      assert published.state == :published
      assert reload_page(p).state == :published
    end
  end

  describe "changing an item's action in place" do
    test "an editor can flip publish to unpublish without freeing the reservation" do
      admin = user(:admin)
      editor = user(:editor)
      rel = release(admin)
      p = page(%{state: :published})
      {:ok, item} = add(rel, p, admin, :publish)

      {:ok, flipped} = CMS.set_release_item_action(item, %{action: :unpublish}, actor: editor)

      assert flipped.action == :unpublish
      assert flipped.status == :pending
      # The reservation never lapsed, so no other release could have taken it.
      assert [_] =
               CMS.list_pending_release_items_for_content!("page", p.id, authorize?: false)

      {:ok, published} = go_live(rel, admin)
      assert published.state == :published
      assert reload_page(p).state == :draft
    end

    test "a release that is no longer composing refuses the flip" do
      admin = user(:admin)
      rel = release(admin)
      p = page()
      {:ok, item} = add(rel, p, admin)
      {:ok, published} = go_live(rel, admin)
      assert published.state == :published

      assert {:error, _} = CMS.set_release_item_action(item, %{action: :unpublish}, actor: admin)
      assert CMS.get_release_item!(item.id, authorize?: false).action == :publish
    end

    test "an applied item's action is history and cannot be rewritten" do
      admin = user(:admin)
      rel = release(admin)
      {:ok, item} = add(rel, page(), admin)
      {:ok, _} = go_live(rel, admin)

      applied = CMS.get_release_item!(item.id, authorize?: false)
      assert applied.status == :applied

      assert {:error, _} =
               CMS.set_release_item_action(applied, %{action: :unpublish}, authorize?: false)
    end

    test "a viewer may not flip an item" do
      admin = user(:admin)
      viewer = user(:viewer)
      rel = release(admin)
      {:ok, item} = add(rel, page(), admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.set_release_item_action(item, %{action: :unpublish}, actor: viewer)
    end
  end
end
