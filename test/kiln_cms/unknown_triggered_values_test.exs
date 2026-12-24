defmodule KilnCMS.UnknownTriggeredValuesTest do
  @moduledoc """
  A value a newer release wrote into an atom column of an AshOban-triggered
  resource (#3508, part B): each column loads it as an `UnknownAtom`, the
  triggers do what they should with the row, and no job acts on a status it
  doesn't know.

  The value is a string this VM has no atom for, written as raw SQL, as the
  newer release would have stored it. With a plain `:atom` every read below
  fails, and every trigger's job fails on every attempt.

  `async: false`: the triggers are drained in this process, and federation is
  turned on in the application env.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import ExUnit.CaptureLog

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Analytics
  alias KilnCMS.Analytics.ReferrerDay
  alias KilnCMS.CMS
  alias KilnCMS.CMS.FormSubmission
  alias KilnCMS.CMS.Propagation
  alias KilnCMS.CMS.SiteBranding
  alias KilnCMS.CMS.WebhookDelivery
  alias KilnCMS.CMS.WebhookEndpoint
  alias KilnCMS.Federation
  alias KilnCMS.Forms
  alias KilnCMS.NewerReleaseRows
  alias KilnCMS.Repo
  alias KilnCMS.Types.UnknownAtom

  defp unknown, do: NewerReleaseRows.unknown()
  defp org_id, do: Accounts.default_org_id()
  defp ago(days), do: DateTime.add(DateTime.utc_now(), -days, :day)
  defp uniq, do: System.unique_integer([:positive])

  defp seed!(resource, attrs),
    do: Ash.Seed.seed!(resource, Map.put_new(attrs, :org_id, org_id()), tenant: org_id())

  defp set!(row, table, column) do
    NewerReleaseRows.triggered_column!(table, row.id, column)
    row
  end

  defp stored(table, row, column), do: NewerReleaseRows.stored_row(table, row.id)[column]

  defp exists?(table, row) do
    %{rows: [[count]]} =
      Repo.query!("SELECT count(*)::int FROM #{table} WHERE id = $1", [Ecto.UUID.dump!(row.id)])

    count == 1
  end

  defp read!(resource, row),
    do: Ash.get!(resource, row.id, authorize?: false, tenant: org_id())

  # The trigger's scheduler and worker, for real. No job may fail.
  defp run!(resource, trigger) do
    log =
      capture_log(fn ->
        assert %{failure: 0, discard: 0} =
                 AshOban.schedule_and_run_triggers({resource, trigger},
                   drain_queues?: true,
                   with_recursion: true,
                   with_scheduled: true
                 )
      end)

    refute log =~ "Error occurred"
  end

  defp user!(attrs) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "utv-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  test "this VM has no atom for the value" do
    assert_raise ArgumentError, fn -> String.to_existing_atom(unknown()) end
  end

  describe "ReferrerDay.source" do
    defp referrer!(attrs) do
      seed!(
        ReferrerDay,
        Map.merge(
          %{
            content_type: "page",
            content_id: Ecto.UUID.generate(),
            source: :other,
            day: Date.add(Date.utc_today(), -2),
            hits: 40
          },
          attrs
        )
      )
    end

    test "loads, and the retention purge still deletes an aged bucket" do
      aged = referrer!(%{inserted_at: ago(4000)}) |> set!("referrer_days", "source")
      recent = referrer!(%{}) |> set!("referrer_days", "source")

      assert read!(ReferrerDay, recent).source == %UnknownAtom{value: unknown()}

      run!(ReferrerDay, :purge_expired)
      refute exists?("referrer_days", aged)
      assert exists?("referrer_days", recent)
    end

    # Published, the known categories would no longer sum to the view total
    # printed beside them, and the difference is the unknown one's count.
    test "hides its item-day's whole breakdown, and no other" do
      content_id = Ecto.UUID.generate()
      referrer!(%{content_id: content_id, source: :direct})
      referrer!(%{content_id: content_id, hits: 1}) |> set!("referrer_days", "source")
      whole = referrer!(%{source: :search})

      cells =
        Date.utc_today()
        |> Date.add(-7)
        |> Analytics.referrers_since!(authorize?: false, tenant: org_id())
        |> Analytics.published_referrer_cells()
        |> Map.new(fn {{_day, _type, id}, breakdown} -> {id, breakdown} end)

      assert Enum.map(cells[content_id], &elem(&1, 0)) == Analytics.referrer_sources()
      assert Enum.all?(cells[content_id], &(elem(&1, 2) == "hidden"))
      assert {:search, 40, 40} in cells[whole.content_id]
    end
  end

  describe "FormSubmission.status and .challenge" do
    defp form!(attrs \\ %{}) do
      slug = "utv-#{uniq()}"
      actor = user!(%{role: :admin})
      form = CMS.create_form!(Map.merge(%{name: "Contact", slug: slug}, attrs), actor: actor)

      CMS.create_form_field!(
        %{form_id: form.id, name: "email", label: "Email", field_type: :email, position: 0},
        actor: actor
      )

      {Forms.get_active(slug), actor}
    end

    defp entry!(form, attrs \\ %{}),
      do:
        seed!(FormSubmission, Map.merge(%{form_id: form.id, data: %{"email" => "a@b.co"}}, attrs))

    defp accepted(form) do
      form
      |> Ash.load!(:accepted_submission_count, authorize?: false, tenant: org_id())
      |> Map.fetch!(:accepted_submission_count)
    end

    test "load, and the spam prune skips an unknown status, whatever its age" do
      {form, _admin} = form!()
      held = entry!(form, %{inserted_at: ago(4000)}) |> set!("form_submissions", "status")

      spam =
        entry!(form, %{status: :spam, inserted_at: ago(4000)})
        |> set!("form_submissions", "challenge")

      assert read!(FormSubmission, held).status == %UnknownAtom{value: unknown()}
      assert read!(FormSubmission, spam).challenge == %UnknownAtom{value: unknown()}

      run!(FormSubmission, :prune_spam)
      assert exists?("form_submissions", held)
      refute exists?("form_submissions", spam)
    end

    test "every known status is either counted or spam" do
      one_of = Ash.Resource.Info.attribute(FormSubmission, :status).constraints[:one_of]
      assert Enum.sort(FormSubmission.counted_statuses() ++ [:spam]) == Enum.sort(one_of)
    end

    # Ties the lists spelled out in `Form.accepted_submission_count` and in the
    # per-address count's SQL to `counted_statuses/0`.
    test "every counted status, and no other, counts toward the limits and the form's count" do
      for status <- Ash.Resource.Info.attribute(FormSubmission, :status).constraints[:one_of],
          stored <- ["a@b.co", nil] do
        {form, _admin} = form!(%{max_entries_per_email: 1})
        entry!(form, %{status: status, limit_email: stored})
        counted? = status in FormSubmission.counted_statuses()

        assert accepted(form) == if(counted?, do: 1, else: 0)

        assert match?({:error, %{"email" => _}}, Forms.submit(form, %{"email" => "a@b.co"})) ==
                 counted?
      end
    end

    test "an unknown status is not mailed, and its job retries" do
      {form, _admin} =
        form!(%{
          notify_email: "team@example.com",
          autoresponder_enabled: true,
          autoresponder_subject: "Thanks",
          autoresponder_body: "We got it."
        })

      entry = entry!(form)
      assert {:ok, _} = Forms.delivery_submission(entry.id, org_id())

      set!(entry, "form_submissions", "status")
      assert {:error, message} = Forms.delivery_submission(entry.id, org_id())
      assert message =~ unknown()

      for worker <- [Forms.NotificationWorker, Forms.AutoresponderWorker] do
        assert {:error, _} =
                 perform_job(worker, %{
                   form_id: form.id,
                   org_id: org_id(),
                   submission_id: entry.id
                 })
      end
    end

    test "an unknown status counts toward neither entry limit, nor the form's count" do
      {form, _admin} = form!(%{max_entries: 1, max_entries_per_email: 1})

      # One counted by its stored address, one by its data (no `limit_email`).
      for attrs <- [%{limit_email: "a@b.co"}, %{}],
          do: form |> entry!(attrs) |> set!("form_submissions", "status")

      assert accepted(form) == 0

      assert {:ok, _} = Forms.submit(form, %{"email" => "a@b.co"})
      assert {:error, {:closed, :full}} = Forms.submit(form, %{"email" => "c@d.co"})
    end

    test "neither re-mark changes an unknown status" do
      {form, admin} = form!()
      entry = entry!(form) |> set!("form_submissions", "status")
      loaded = read!(FormSubmission, entry)

      for mark <- [&CMS.mark_form_submission_spam/3, &CMS.mark_form_submission_reviewed/3] do
        assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{}]}} =
                 mark.(loaded, %{}, actor: admin, tenant: org_id())
      end

      assert stored("form_submissions", entry, "status") == unknown()
    end
  end

  describe "Propagation.kind and .cdn_status" do
    defp propagation!(attrs \\ %{}) do
      seed!(
        Propagation,
        Map.merge(
          %{
            kind: :publish,
            event: "page.published",
            document_type: "page",
            document_id: Ecto.UUID.generate(),
            transitioned_at: DateTime.utc_now(),
            endpoints_expected: 0
          },
          attrs
        )
      )
    end

    for column <- ~w(kind cdn_status) do
      test "#{column} loads, and the prune still deletes an aged record" do
        column = unquote(column)
        aged = propagation!(%{transitioned_at: ago(4000)}) |> set!("propagations", column)
        recent = propagation!() |> set!("propagations", column)

        assert Map.fetch!(read!(Propagation, recent), String.to_existing_atom(column)) ==
                 %UnknownAtom{value: unknown()}

        run!(Propagation, :prune_propagations)
        refute exists?("propagations", aged)
        assert exists?("propagations", recent)
      end
    end

    test "a record whose purge status is unknown is not settled; one of an unknown kind is" do
      waiting = propagation!() |> set!("propagations", "cdn_status")
      done = propagation!() |> set!("propagations", "kind")

      for record <- [waiting, done], do: :ok = KilnCMS.Propagation.settle(record.id, org_id())

      assert is_nil(read!(Propagation, waiting).completed_at)
      assert read!(Propagation, done).completed_at
      # In no window: neither kind's numbers count it.
      assert KilnCMS.Propagation.percentiles(org_id(), kind: :withdraw).no_endpoints == 0
    end

    test "every known purge status but :pending settles" do
      for status <- Ash.Resource.Info.attribute(Propagation, :cdn_status).constraints[:one_of] do
        record = propagation!(%{cdn_status: status})
        :ok = KilnCMS.Propagation.settle(record.id, org_id())

        assert is_nil(read!(Propagation, record).completed_at) == (status == :pending),
               "cdn_status #{status}"
      end
    end
  end

  describe "SiteBranding.theme" do
    test "loads, resolves to the standard theme, and the icon re-check leaves it alone" do
      on_exit(fn -> KilnCMS.Cache.bust_branding(org_id()) end)
      Req.Test.stub(KilnCMS.Branding.AppIcon, &Plug.Conn.send_resp(&1, 404, ""))

      previous = Application.get_env(:kiln_cms, :csp_img_src, [])
      Application.put_env(:kiln_cms, :csp_img_src, ["icons.test"])
      on_exit(fn -> Application.put_env(:kiln_cms, :csp_img_src, previous) end)

      row =
        seed!(SiteBranding, %{
          theme: :editorial,
          app_icon_url: "https://icons.test/icon.png",
          app_icon_size: 512
        })
        |> set!("site_branding", "theme")

      KilnCMS.Cache.bust_branding(org_id())

      assert read!(SiteBranding, row).theme == %UnknownAtom{value: unknown()}
      assert KilnCMS.Branding.for_org(org_id()).theme == :standard

      opts = [tenant: org_id(), authorize?: false]

      # The trigger's read and its action, without its policy check: the
      # resource's own write policy refuses the trigger's update today,
      # whatever the theme.
      assert [due] = Ash.read!(SiteBranding, [action: :with_app_icon] ++ opts)
      assert CMS.reverify_site_branding_app_icon!(due, opts).app_icon_verify_failures == 1
      assert stored("site_branding", row, "theme") == unknown()
    end
  end

  describe "WebhookDelivery.status" do
    defp endpoint! do
      seed!(WebhookEndpoint, %{
        url: "https://hooks.test/#{uniq()}",
        secret_encrypted: KilnCMS.Keys.Vault.encrypt("s3cret-s3cret-s3cret"),
        events: ["page.published"],
        active: true
      })
    end

    defp webhook!(attrs) do
      seed!(
        WebhookDelivery,
        Map.merge(
          %{event: "page.published", payload: %{"id" => Ecto.UUID.generate(), "body" => "x"}},
          attrs
        )
      )
    end

    test "loads, and neither trigger touches an aged row, a retraction or not" do
      rows =
        for retraction <- [true, false] do
          webhook!(%{retraction: retraction, inserted_at: ago(4000)})
          |> set!("webhook_deliveries", "status")
        end

      for trigger <- [:prune_deliveries, :scrub_retraction_payloads],
          do: run!(WebhookDelivery, trigger)

      for row <- rows do
        assert read!(WebhookDelivery, row).status == %UnknownAtom{value: unknown()}
        assert stored("webhook_deliveries", row, "payload") == row.payload
      end
    end

    # Ties the prune's list to `one_of`: a status added to one and not the
    # other fails here.
    test "the prune deletes an aged row of every known status but a failed retraction" do
      one_of = Ash.Resource.Info.attribute(WebhookDelivery, :status).constraints[:one_of]

      rows =
        for status <- one_of, retraction <- [true, false], into: %{} do
          {{status, retraction},
           webhook!(%{status: status, retraction: retraction, inserted_at: ago(4000)})}
        end

      recent = webhook!(%{status: :succeeded})
      run!(WebhookDelivery, :prune_deliveries)

      kept = for {key, row} <- rows, exists?("webhook_deliveries", row), do: key
      assert kept == [{:failed, true}]
      assert exists?("webhook_deliveries", recent)
    end

    test "a job that names the row sends nothing, leaves it as it is, and retries" do
      Req.Test.stub(KilnCMS.Webhooks, fn _conn -> flunk("sent") end)
      row = webhook!(%{endpoint_id: endpoint!().id}) |> set!("webhook_deliveries", "status")

      log =
        capture_log(fn ->
          assert {:error, message} =
                   perform_job(KilnCMS.Webhooks.DeliveryWorker, %{
                     delivery_id: row.id,
                     org_id: org_id()
                   })

          assert message =~ unknown()
        end)

      assert log =~ "not sent"

      assert %{"attempts" => 0, "last_error" => nil} =
               NewerReleaseRows.stored_row("webhook_deliveries", row.id)

      assert stored("webhook_deliveries", row, "status") == unknown()
    end
  end

  describe "Federation.Delivery.activity_type and .state" do
    setup do
      KilnCMS.FederationFixtures.enable_deployment!()
      KilnCMS.FederationFixtures.enable_site!(org_id())
      :ok
    end

    defp federation!(attrs \\ %{}) do
      seed!(
        Federation.Delivery,
        Map.merge(
          %{
            inbox_uri: "https://remote.example/inbox",
            activity_type: :create,
            activity: %{"type" => "Create", "id" => "https://kiln.example/ap/activity/1"}
          },
          attrs
        )
      )
    end

    defp deliver(row),
      do: perform_job(Federation.DeliveryWorker, %{delivery_id: row.id, org_id: org_id()})

    for column <- ~w(activity_type state) do
      test "#{column} loads, and neither the prune nor a delete fails on it" do
        column = unquote(column)
        aged = federation!(%{inserted_at: ago(4000)}) |> set!("federation_deliveries", column)
        recent = federation!() |> set!("federation_deliveries", column)

        assert Map.fetch!(read!(Federation.Delivery, recent), String.to_existing_atom(column)) ==
                 %UnknownAtom{value: unknown()}

        run!(Federation.Delivery, :prune_deliveries)
        assert exists?("federation_deliveries", recent)

        # The trigger's own destroy, on the row its worker would load: the
        # resource's policies don't admit the trigger yet, so the run above
        # selects no row, whatever its state.
        assert :ok =
                 Federation.Delivery
                 |> read!(aged)
                 |> Ash.destroy(authorize?: false, tenant: org_id())
      end
    end

    test "a job for a row in an unknown state sends nothing, leaves it, and retries" do
      Req.Test.stub(KilnCMS.Federation, fn _conn -> flunk("sent") end)
      row = federation!() |> set!("federation_deliveries", "state")

      assert capture_log(fn -> assert {:error, _} = deliver(row) end) =~ "not sent"
      assert stored("federation_deliveries", row, "state") == unknown()
      assert stored("federation_deliveries", row, "attempts") == 0
    end

    test "an activity of an unknown type is delivered as stored" do
      Req.Test.stub(KilnCMS.Federation, &Plug.Conn.send_resp(&1, 202, ""))
      row = federation!() |> set!("federation_deliveries", "activity_type")

      assert :ok = deliver(row)
      assert stored("federation_deliveries", row, "state") == "delivered"
      assert stored("federation_deliveries", row, "activity_type") == unknown()
    end
  end

  describe "User.nav_preset and .status_marks" do
    # Skipping such an account would leave an expired role on it.
    test "load, and an expired temporary role is still taken away" do
      user =
        user!(%{granted_role: :editor, granted_role_expires_at: ago(1)})
        |> set!("users", "nav_preset")
        |> set!("users", "status_marks")

      loaded = Ash.get!(User, user.id, authorize?: false)
      assert loaded.nav_preset == %UnknownAtom{value: unknown()}
      assert loaded.status_marks == %UnknownAtom{value: unknown()}
      assert KilnCMSWeb.ConsoleNav.preset(loaded) == :everything
      assert KilnCMSWeb.CoreComponents.status_marks(loaded) == :words

      run!(User, :expire_role_grants)
      assert is_nil(Ash.get!(User, user.id, authorize?: false).granted_role)
      assert stored("users", user, "nav_preset") == unknown()
      assert stored("users", user, "status_marks") == unknown()
    end
  end
end
