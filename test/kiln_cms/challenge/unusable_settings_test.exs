defmodule KilnCMS.Challenge.UnusableSettingsTest do
  @moduledoc """
  The security signal for a site whose own human-verification settings can't be
  used (#4017): one `form_check_unusable` event per site since those settings
  were last saved, which raises one alert of the same name to that site's
  admins and its subscribed webhooks. Faults that pass by themselves, and the
  operator's own keys, record nothing. The event says why and on which form:
  never a key, the provider's answer, or anything of the submission.

  `async: false`: human verification, the scanner, the store and the alert
  switch are all application env.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]

  import KilnCMS.FormUploadCase,
    only: [uploads_on: 1, upload: 2, docx: 0, recording_scanner: 0]

  alias KilnCMS.Accounts
  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.Gate
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.Challenge.UnusableSettings
  alias KilnCMS.ChallengeFixtures
  alias KilnCMS.CMS
  alias KilnCMS.FormFixtures
  alias KilnCMS.Forms
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.OrgFixtures
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Test.SecurityAlerts

  @moduletag :capture_log
  @moduletag :tmp_dir

  @secret "own-secret-value"
  @token "visitor-token"
  @visitor "visitor-4017@example.com"
  @ip "203.0.113.77"
  @kind "form_check_unusable"

  setup :uploads_on

  setup do
    SecurityAlerts.enable()
    admin = FormFixtures.admin()
    org = OrgFixtures.org("unu")
    other = OrgFixtures.org("unu-other")
    on_exit(fn -> Enum.each([org, other], &Cache.bust_site_challenge(&1.id)) end)

    save!(org, admin)
    provider_refuses_secret()

    %{
      admin: admin,
      org: org,
      other: other,
      site_admin: member(org),
      other_admin: member(other),
      form: form!(org, admin)
    }
  end

  defp save!(org, admin, attrs \\ %{}) do
    %{provider: "turnstile", site_key: "own-site-key", secret_key: @secret}
    |> Map.merge(attrs)
    |> CMS.save_site_challenge_settings!(tenant: org, actor: admin)
  end

  defp member(org) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "unu-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: :admin
    })

    user
  end

  # A form with an optional file field, so one form shows both outcomes.
  defp form!(org, admin, file \\ %{required: false}) do
    form = FormFixtures.form!(%{challenge: :always}, actor: admin, tenant: org)

    CMS.create_form_field!(
      Map.merge(
        %{form_id: form.id, name: "cv", label: "CV", field_type: :file, position: 9},
        file
      ),
      actor: admin,
      tenant: org
    )

    Forms.get_active(form.slug, org.id)
  end

  defp siteverify(status, answer) do
    Req.Test.stub(Challenge, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(answer))
    end)
  end

  # Turnstile answers a wrong secret with a 400.
  defp provider_refuses_secret,
    do: siteverify(400, %{"success" => false, "error-codes" => ["invalid-input-secret"]})

  defp put_column(org, set) do
    {1, _} =
      Repo.update_all(
        from(r in "site_challenge_settings", where: r.org_id == type(^org.id, :binary_id)),
        set: set
      )

    Cache.bust_site_challenge(org.id)
  end

  defp break_secret(ctx),
    do: put_column(ctx.org, secret_encrypted: :crypto.strong_rand_bytes(48))

  defp lose_provider(ctx) do
    save!(ctx.org, ctx.admin, %{provider: "fake"})
    ChallengeFixtures.enable!(provider: "turnstile")
  end

  defp submit(form, params \\ %{}) do
    Forms.submit(form, Map.merge(%{"email" => @visitor, "_kiln_challenge" => @token}, params),
      remote_ip: @ip,
      client_key: "test-#{System.unique_integer([:positive])}"
    )
  end

  defp events(ctx, org \\ nil) do
    Security.list_events!(%{type: :form_check_unusable},
      actor: ctx.admin,
      tenant: (org || ctx.org).id
    )
  end

  defp bells, do: Notification |> Repo.all() |> Enum.filter(&(&1.event == :security_alert))

  defp now, do: DateTime.utc_now()

  # Moves what the site has already heard, and its settings, into the past, so
  # a save in the same microsecond can't tie with either.
  defp age(ctx) do
    past = DateTime.add(now(), -60)
    put_column(ctx.org, updated_at: DateTime.add(past, -60))

    Repo.update_all(from(e in "security_events", where: e.type == @kind),
      set: [inserted_at: past]
    )
  end

  @causes [
    {"a stored secret that doesn't decrypt", :break_secret, "secret_unreadable"},
    {"a secret the provider refuses", :none, "secret_refused"},
    {"a provider that is gone", :lose_provider, "provider_gone"}
  ]

  defp cause(:break_secret, ctx), do: break_secret(ctx)
  defp cause(:lose_provider, ctx), do: lose_provider(ctx)
  defp cause(:none, _ctx), do: :ok

  for {name, setup, reason} <- @causes do
    test "#{name}: a held entry records one event, naming the reason and form only", ctx do
      cause(unquote(setup), ctx)

      assert {:ok, %{challenge: :unavailable, status: :spam}} = submit(ctx.form)
      assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)

      assert [event] = events(ctx)

      assert event.metadata == %{
               "reason" => unquote(reason),
               "form_id" => ctx.form.id,
               "form_slug" => ctx.form.slug
             }

      assert {event.target_type, event.target_id} == {"form", ctx.form.id}

      assert {event.actor_id, event.actor_label, event.ip, event.user_agent} ==
               {nil, nil, nil, nil}

      assert [%{"kind" => @kind}] = SecurityAlerts.dispatches()
    end

    test "#{name}: a refused file submission records it too", ctx do
      recording_scanner()
      cause(unquote(setup), ctx)

      assert {:error, _refused} = submit(ctx.form, %{"cv" => upload(ctx, docx())})

      assert [%{metadata: %{"reason" => unquote(reason)}}] = events(ctx)
      refute_received {:scanned, _path}
    end
  end

  test "a form closed because it needs a file and the provider is gone records it", ctx do
    form = form!(ctx.org, ctx.admin, %{required: true})
    lose_provider(ctx)

    assert {:error, {:closed, :uploads_off}} = submit(form)
    assert [%{metadata: %{"reason" => "provider_gone"}}] = events(ctx)
  end

  test "a gone provider is noticed without a token; the honeypot notices nothing", ctx do
    required = form!(ctx.org, ctx.admin, %{required: true})
    lose_provider(ctx)
    trap = %{Forms.honeypot_field() => "http://spam.example"}

    assert {:ok, :discarded} = submit(ctx.form, trap)
    assert {:error, {:closed, :uploads_off}} = submit(required, trap)
    assert events(ctx) == []

    assert {:ok, %{challenge: :unavailable}} = submit(ctx.form, %{"_kiln_challenge" => nil})
    assert [%{metadata: %{"reason" => "provider_gone"}}] = events(ctx)
  end

  test "a plugin's provider that says the secret is refused counts", ctx do
    # As the settings page saves a row that exists: `:save` over one keeps its
    # secret, which belongs to the provider before.
    [row] = CMS.list_site_challenge_settings!(tenant: ctx.org, actor: ctx.admin)

    CMS.update_site_challenge_settings!(row, %{provider: "fake", secret_key: @secret},
      tenant: ctx.org,
      actor: ctx.admin
    )

    assert {:ok, %{challenge: :unavailable}} =
             submit(ctx.form, %{"_kiln_challenge" => "not-configured"})

    assert [%{metadata: %{"reason" => "secret_refused"}}] = events(ctx)
  end

  describe "what passes by itself, or isn't the site's, records nothing:" do
    test "a provider that is down, busy, or answers nonsense", ctx do
      for {status, answer} <- [
            {503, %{"error" => "down"}},
            {429, %{}},
            {200, %{"success" => false, "error-codes" => ["internal-error"]}},
            {200, ["nonsense"]}
          ] do
        siteverify(status, answer)
        assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
      end

      Req.Test.stub(Challenge, &Req.Test.transport_error(&1, :timeout))
      assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
      assert {:error, _} = submit(ctx.form, %{"cv" => upload(ctx, docx())})

      assert events(ctx) == []
      assert SecurityAlerts.dispatches() == []
    end

    test "a check this node could not run", ctx do
      full = start_supervised!({Task.Supervisor, max_children: 0})
      ChallengeFixtures.enable!(task_supervisor: full)

      assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
      assert events(ctx) == []
    end

    test "a row that can't be read, before the check or during it", ctx do
      form = SiteSettings.pin(ctx.form)

      Repo.query!(
        "ALTER TABLE site_challenge_settings DROP CONSTRAINT site_challenge_settings_mode_must_be_known"
      )

      put_column(ctx.org, mode: "no-such-mode")

      assert SiteSettings.for_form(form).held == nil
      assert {:ok, %{challenge: :unavailable}} = submit(form)

      assert SiteSettings.for_form(ctx.form).held == :settings_unreadable
      assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
      assert {:error, _} = submit(ctx.form, %{"cv" => upload(ctx, docx())})

      assert events(ctx) == []
    end

    test "keys changed behind the page the visitor had", ctx do
      form = SiteSettings.pin(ctx.form)
      put_column(ctx.org, site_key: "moved-on")

      assert {:ok, %{challenge: :unavailable}} = submit(form)
      assert events(ctx) == []
    end

    test "a missing token, a bad one, and one that passes", ctx do
      assert {:ok, %{challenge: :missing}} = submit(ctx.form, %{"_kiln_challenge" => nil})

      siteverify(200, %{"success" => false, "error-codes" => ["invalid-input-response"]})
      assert {:error, _} = submit(ctx.form)

      host = "#{ctx.org.slug}.#{KilnCMSWeb.Tenant.base_host()}"
      siteverify(200, %{"success" => true, "hostname" => host, "action" => "form"})
      assert {:ok, %{challenge: :passed}} = submit(ctx.form)

      assert events(ctx) == []
    end

    test "the operator's own secret, unreadable or refused", ctx do
      form = form!(ctx.other, ctx.admin)
      ChallengeFixtures.enable!(provider: "recaptcha")
      siteverify(200, %{"success" => false, "error-codes" => ["invalid-input-secret"]})
      assert {:ok, %{challenge: :unavailable}} = submit(form)

      ChallengeFixtures.enable!(
        provider: "recaptcha",
        secret_key: {:file, %{"path" => "/nonexistent/kiln-4017"}}
      )

      assert {:ok, %{challenge: :unavailable}} = submit(form)

      assert events(ctx, ctx.other) == []
      assert SecurityAlerts.dispatches() == []
    end

    test "files that are off for another reason", ctx do
      form = form!(ctx.org, ctx.admin, %{required: true})
      KilnCMS.FormUploadCase.no_scanner()

      assert {:error, {:closed, :uploads_off}} = submit(form)
      assert events(ctx) == []
    end
  end

  describe "once per site" do
    test "another form's hold, for another reason, records nothing more", ctx do
      second = form!(ctx.org, ctx.admin)

      assert {:ok, _} = submit(ctx.form)
      break_secret(ctx)
      assert {:ok, _} = submit(second)

      assert [%{target_id: id}] = events(ctx)
      assert id == ctx.form.id
    end

    # The sandbox shares one connection, so these run one after another: this
    # covers the re-read inside the locked transaction, not the advisory lock
    # across connections.
    test "two at once record one event", ctx do
      results =
        1..4
        |> Enum.map(fn _ ->
          Task.async(fn -> UnusableSettings.record(ctx.form, :secret_refused, now()) end)
        end)
        |> Enum.map(&Task.await/1)

      assert Enum.sort(results) == [
               :already_recorded,
               :already_recorded,
               :already_recorded,
               :recorded
             ]

      assert [_one] = events(ctx)
    end

    test "a save that changes something starts again, one that changes nothing does not", ctx do
      assert {:ok, _} = submit(ctx.form)
      age(ctx)

      save!(ctx.org, ctx.admin)
      assert {:ok, _} = submit(ctx.form)
      assert {:ok, _} = submit(ctx.form)
      assert length(events(ctx)) == 2
      age(ctx)

      [row] = CMS.list_site_challenge_settings!(tenant: ctx.org, actor: ctx.admin)

      CMS.update_site_challenge_settings!(row, %{secret_key: "another-secret"},
        tenant: ctx.org,
        actor: ctx.admin
      )

      assert {:ok, _} = submit(ctx.form)
      assert length(events(ctx)) == 3
      age(ctx)

      # Nothing was edited, so nothing was saved.
      [row] = CMS.list_site_challenge_settings!(tenant: ctx.org, actor: ctx.admin)
      CMS.update_site_challenge_settings!(row, %{}, tenant: ctx.org, actor: ctx.admin)
      assert {:ok, _} = submit(ctx.form)
      assert length(events(ctx)) == 3
    end

    test "a check that began before the save records nothing", ctx do
      began = now()
      age(ctx)
      save!(ctx.org, ctx.admin)

      for reason <- [:secret_refused, :secret_unreadable, :provider_gone],
          do: assert(UnusableSettings.record(ctx.form, reason, began) == :changed)

      assert events(ctx) == []
    end

    test "a cause that no longer holds, or settings no longer in force, record nothing", ctx do
      assert UnusableSettings.record(ctx.form, :secret_unreadable, now()) == :changed
      assert UnusableSettings.record(ctx.form, :provider_gone, now()) == :changed

      save!(ctx.org, ctx.admin, %{mode: :off})
      assert UnusableSettings.record(ctx.form, :secret_refused, now()) == :changed

      [row] = CMS.list_site_challenge_settings!(tenant: ctx.org, actor: ctx.admin)
      CMS.reset_site_challenge_settings!(row, tenant: ctx.org, actor: ctx.admin)
      assert UnusableSettings.record(ctx.form, :secret_refused, now()) == :changed

      assert events(ctx) == []
    end

    test "a new one once retention has pruned the event", ctx do
      assert {:ok, _} = submit(ctx.form)
      Repo.delete_all(from(e in "security_events", where: e.type == @kind))

      assert {:ok, _} = submit(ctx.form)
      assert [_reminder] = events(ctx)
    end

    test "each site has its own", ctx do
      save!(ctx.other, ctx.admin)
      theirs = form!(ctx.other, ctx.admin)

      assert {:ok, _} = submit(ctx.form)
      assert {:ok, _} = submit(theirs)

      assert [%{target_id: ours}] = events(ctx)
      assert [%{target_id: other}] = events(ctx, ctx.other)
      assert {ours, other} == {ctx.form.id, theirs.id}
    end
  end

  test "a failure to record never reaches the visitor", ctx do
    Security.with_actor(nil, fn ->
      assert UnusableSettings.record(ctx.form, :secret_refused, now()) == :error
      assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
    end)

    assert events(ctx) == []
    assert UnusableSettings.record(%{id: nil, org_id: nil}, :secret_refused, now()) == :error
    assert Gate.files_refused(%{challenge: :off}) == :ok
  end

  test "an alert that can't be claimed keeps no event, so the next submission tries again", ctx do
    Repo.query!(
      "ALTER TABLE security_alert_dispatches ADD CONSTRAINT refuse_4017 " <>
        "CHECK (kind <> 'form_check_unusable')"
    )

    assert {:ok, %{challenge: :unavailable}} = submit(ctx.form)
    assert events(ctx) == []

    Repo.query!("ALTER TABLE security_alert_dispatches DROP CONSTRAINT refuse_4017")

    assert {:ok, _} = submit(ctx.form)
    assert [_event] = events(ctx)
    assert [%{"kind" => @kind}] = SecurityAlerts.dispatches()
  end

  test "nobody but the recorder and the site's admins reads the check's events", ctx do
    assert {:ok, _} = submit(ctx.form)
    since = DateTime.add(now(), -60)
    read = &Security.form_check_unusable_events(since, actor: &1, tenant: ctx.org.id)

    assert {:ok, [_]} = read.(Security.system())
    assert {:ok, [_]} = read.(ctx.site_admin)
    assert {:ok, []} = read.(ctx.other_admin)
    assert {:ok, []} = read.(nil)
    assert {:ok, []} = read.(Security.alerts_system())
  end

  describe "the alert" do
    defp endpoint!(org, admin) do
      CMS.create_webhook_endpoint!(
        %{
          url: "https://hooks.example.com/#{org.slug}",
          events: ["security.form_check_unusable"]
        },
        actor: admin,
        tenant: org.id
      )
    end

    defp deliveries do
      CMS.WebhookDelivery
      |> Repo.all()
      |> Enum.filter(&(&1.event == "security.form_check_unusable"))
    end

    defp mails(acc \\ []) do
      receive do
        {:email, mail} -> mails([mail | acc])
      after
        0 -> acc
      end
    end

    for {name, setup, fix} <- [
          {"secret_unreadable", :break_secret, "SECRET_KEY_BASE"},
          {"secret_refused", :none, "refuses the saved secret key"},
          {"provider_gone", :lose_provider, "no longer available"}
        ] do
      test "#{name}: the site's admins get a bell and an email, its webhook a delivery", ctx do
        endpoint = endpoint!(ctx.org, ctx.admin)
        endpoint!(ctx.other, ctx.admin)
        cause(unquote(setup), ctx)

        assert {:ok, _} = submit(ctx.form)
        assert {:ok, _} = submit(ctx.form)
        SecurityAlerts.deliver()
        Oban.drain_queue(queue: :mail, with_recursion: true)

        assert [bell] = bells()
        assert bell.user_id == ctx.site_admin.id
        assert bell.excerpt =~ "human-verification settings can't be used"
        assert bell.excerpt =~ ctx.form.slug

        assert [delivery] = deliveries()
        assert delivery.endpoint_id == endpoint.id
        assert delivery.payload["kind"] == @kind

        assert delivery.payload["event"]["metadata"] == %{
                 "reason" => unquote(name),
                 "form_id" => ctx.form.id,
                 "form_slug" => ctx.form.slug
               }

        # Another site's admins hear nothing.
        assert [mail] = mails()
        assert [{_name, address}] = mail.to
        assert address == to_string(ctx.site_admin.email)
        assert mail.html_body =~ unquote(fix)
        assert mail.html_body =~ ctx.form.slug
        assert mail.html_body =~ "/editor/human-verification"

        for text <- [bell.excerpt, Jason.encode!(delivery.payload), mail.html_body, mail.subject],
            private <- [@secret, "own-site-key", @token, @visitor, @ip, "invalid-input-secret"] do
          refute text =~ private
        end
      end
    end

    test "a first fix that doesn't work, in the same window, is told by the summary", ctx do
      assert {:ok, _} = submit(ctx.form)
      SecurityAlerts.deliver()
      age(ctx)
      save!(ctx.org, ctx.admin)
      assert {:ok, _} = submit(ctx.form)

      assert [_, _] = events(ctx)
      assert [%{"id" => id}] = SecurityAlerts.dispatches()
      Oban.drain_queue(queue: :mail, with_recursion: true)
      mails()

      SecurityAlerts.close_window(id)
      SecurityAlerts.backdate_events()
      SecurityAlerts.deliver()
      Oban.drain_queue(queue: :mail, with_recursion: true)

      assert [mail] = mails()
      assert mail.html_body =~ "saved again after the first alert"
      assert mail.html_body =~ "/editor/human-verification"
    end

    test "a site that turned the kind off records the event and tells nobody", ctx do
      endpoint!(ctx.org, ctx.admin)

      CMS.save_site_security_alerts!(%{disabled_kinds: [@kind]},
        actor: ctx.admin,
        tenant: ctx.org.id
      )

      # Turning a kind off sends a notice of its own.
      SecurityAlerts.deliver()
      before = length(bells())

      assert {:ok, _} = submit(ctx.form)
      assert [_event] = events(ctx)
      SecurityAlerts.deliver()

      assert length(bells()) == before
      assert deliveries() == []
    end

    test "is a site kind, on by default, and a webhook event" do
      assert :form_check_unusable in Alerts.site_kinds()
      refute :form_check_unusable in Alerts.platform_kinds()
      refute @kind in Alerts.default_disabled_kinds()
      assert "security.form_check_unusable" in Alerts.webhook_events()
      assert Alerts.event_types(:form_check_unusable) == [:form_check_unusable]

      assert Alerts.classify(%{type: :form_check_unusable, metadata: %{}}) ==
               [{:form_check_unusable, :site}]
    end
  end

  test "a site's own faults are counted under the documented metric value", ctx do
    config = SiteSettings.for_org(ctx.org.id)
    break_secret(ctx)

    assert {:error, {:unavailable, :secret_unreadable}} =
             result = Challenge.verify(config, "t", :form)

    assert Challenge.result_class(result) == :not_configured
  end
end
