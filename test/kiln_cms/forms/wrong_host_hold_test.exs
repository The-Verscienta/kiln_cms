defmodule KilnCMS.Forms.WrongHostHoldTest do
  @moduledoc """
  The security signal for a form's first `wrong_host` hold (#2503): one
  `form_entry_held_wrong_host` event per form, which raises one
  `form_held_wrong_host` alert to the site's admins and its subscribed
  webhooks. Later holds on the form, and holds for any other reason, record
  nothing. The event names the form only: no address, no entry values, no
  reported host.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` and
  `KilnCMS.Test.SecurityAlerts.enable/0` write application env, and one test
  stands in for the repo in `Ecto.Repo.Registry`.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :capture_log

  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures
  import KilnCMS.Test.FailingReads, only: [around_reads: 5]

  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.WrongHostHold
  alias KilnCMS.Notifications.Notification
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Alerts
  alias KilnCMS.Test.SecurityAlerts

  @visitor "visitor-#{__MODULE__}@example.com"
  @ip "203.0.113.77"

  setup do
    enable!()
    SecurityAlerts.enable()
    admin = KilnCMS.FormFixtures.admin()
    Process.put(:wrong_host_admin, admin)

    endpoint =
      CMS.create_webhook_endpoint!(
        %{url: "https://hooks.example.com/held", events: ["security.form_held_wrong_host"]},
        actor: admin
      )

    form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)
    other = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: admin)

    %{
      admin: admin,
      endpoint: endpoint,
      form: Forms.get_active(form.slug),
      other: Forms.get_active(other.slug)
    }
  end

  defp submit(form, token) do
    extra = if token, do: %{"_kiln_challenge" => token}, else: %{}
    Forms.submit(form, Map.merge(%{"email" => @visitor}, extra), remote_ip: @ip)
  end

  defp held_events do
    Security.list_events!(%{type: :form_entry_held_wrong_host},
      actor: platform_admin(),
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end

  defp platform_admin, do: Process.get(:wrong_host_admin)

  defp bells, do: Notification |> Repo.all() |> Enum.filter(&(&1.event == :security_alert))

  defp deliveries do
    CMS.WebhookDelivery
    |> Repo.all()
    |> Enum.filter(&(&1.event == "security.form_held_wrong_host"))
  end

  test "the first wrong-host hold on a form records one event, naming the form only", ctx do
    assert {:ok, %{challenge: :wrong_host, status: :spam}} = submit(ctx.form, "wrong-host")

    assert [event] = held_events()
    assert event.target_type == "form"
    assert event.target_id == ctx.form.id
    assert event.actor_id == nil
    assert event.actor_label == nil
    assert event.ip == nil
    assert event.user_agent == nil
    assert event.metadata == %{"form_id" => ctx.form.id, "form_slug" => ctx.form.slug}

    encoded = Jason.encode!(Map.take(event, [:metadata, :ip, :user_agent, :actor_label]))
    refute encoded =~ @visitor
    refute encoded =~ @ip
    refute encoded =~ "evil.example.net"
  end

  test "a second hold on the same form records nothing; another form's first does", ctx do
    assert {:ok, _} = submit(ctx.form, "wrong-host")
    assert {:ok, _} = submit(ctx.form, "wrong-host")
    assert WrongHostHold.record(ctx.form) == :already_recorded
    assert [_one] = held_events()

    assert {:ok, _} = submit(ctx.other, "wrong-host")

    assert ctx.form.id in Enum.map(held_events(), & &1.target_id)
    assert ctx.other.id in Enum.map(held_events(), & &1.target_id)
    assert length(held_events()) == 2
  end

  test "other outcomes record nothing", ctx do
    assert {:ok, %{challenge: :missing}} = submit(ctx.form, nil)
    assert {:ok, %{challenge: :unavailable}} = submit(ctx.form, "down")
    assert {:ok, %{challenge: :passed}} = submit(ctx.form, "pass")
    assert {:error, _} = submit(ctx.form, "fail")

    assert held_events() == []
    assert SecurityAlerts.dispatches() == []
  end

  # The sandbox shares one connection, so these run one after another: this
  # covers the re-read inside the locked transaction, not the advisory lock
  # across connections.
  test "repeated first holds record one event", ctx do
    results =
      1..4
      |> Enum.map(fn _ -> Task.async(fn -> WrongHostHold.record(ctx.form) end) end)
      |> Enum.map(&Task.await/1)

    assert Enum.count(results, &(&1 == :recorded)) == 1
    assert Enum.count(results, &(&1 == :already_recorded)) == 3
    assert [_one] = held_events()
  end

  test "a refused existence check records nothing and never reaches the visitor", ctx do
    Security.with_actor(nil, fn ->
      assert WrongHostHold.record(ctx.form) == :error
      assert {:ok, %{challenge: :wrong_host}} = submit(ctx.form, "wrong-host")
    end)

    assert held_events() == []
    assert WrongHostHold.record(%{id: nil, org_id: nil}) == :error
  end

  test "an alert that can't be claimed keeps no event, so the next hold tries again", ctx do
    Repo.query!(
      "ALTER TABLE security_alert_dispatches ADD CONSTRAINT refuse_4097 " <>
        "CHECK (kind <> 'form_held_wrong_host')"
    )

    assert {:ok, %{challenge: :wrong_host, status: :spam, id: id}} =
             submit(ctx.form, "wrong-host")

    # The visitor's entry is kept; the event and its alert are not.
    assert %{form_id: form_id} = Repo.get!(CMS.FormSubmission, id)
    assert form_id == ctx.form.id
    assert held_events() == []
    assert SecurityAlerts.dispatches() == []

    Repo.query!("ALTER TABLE security_alert_dispatches DROP CONSTRAINT refuse_4097")

    assert {:ok, %{challenge: :wrong_host}} = submit(ctx.form, "wrong-host")
    assert [%{target_id: target}] = held_events()
    assert target == ctx.form.id
    assert [%{"kind" => "form_held_wrong_host"}] = SecurityAlerts.dispatches()
  end

  # A call to a pool that has stopped is an exit, which `rescue` doesn't catch.
  test "a connection that can't be had never reaches the visitor", ctx do
    {dead, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^dead, _reason}

    # The real repo with that process as its pool, for the reads of the security
    # log only. This process stands in for the repo's, so the registry forgets it
    # when the test ends.
    real = Repo.get_dynamic_repo()
    meta = %{Ecto.Repo.Registry.lookup(real) | pid: dead}
    :ok = Ecto.Repo.Registry.associate(self(), nil, meta)
    stopped = self()

    log =
      capture_log(fn ->
        around_reads(
          :event,
          fn -> Repo.put_dynamic_repo(stopped) end,
          fn -> Repo.put_dynamic_repo(real) end,
          fn ->
            assert {:ok, %{challenge: :wrong_host, status: :spam}} =
                     submit(ctx.form, "wrong-host")
          end,
          action: :form_wrong_host_hold
        )
      end)

    assert log =~ "Could not record a form's first wrong-host hold"
    assert log =~ "no process"
    refute log =~ ctx.form.id
    assert held_events() == []
  end

  test "it raises one form_held_wrong_host alert: bell, mail and webhook", ctx do
    assert {:ok, _} = submit(ctx.form, "wrong-host")
    assert {:ok, _} = submit(ctx.form, "wrong-host")

    assert [dispatch] = SecurityAlerts.dispatches()
    assert dispatch["kind"] == "form_held_wrong_host"

    SecurityAlerts.deliver()

    assert [bell | _] = bells()
    assert bell.excerpt =~ "A form entry was held"
    assert bell.excerpt =~ ctx.form.slug
    assert ctx.admin.id in Enum.map(bells(), & &1.user_id)

    assert [delivery] = deliveries()
    assert delivery.endpoint_id == ctx.endpoint.id
    assert delivery.payload["kind"] == "form_held_wrong_host"
    assert delivery.payload["event"]["type"] == "form_entry_held_wrong_host"
    assert delivery.payload["event"]["target_id"] == ctx.form.id
    assert delivery.payload["event"]["metadata"]["form_slug"] == ctx.form.slug

    payload = Jason.encode!(delivery.payload)
    refute payload =~ @visitor
    refute payload =~ @ip
    refute payload =~ "evil.example.net"

    Oban.drain_queue(queue: :mail, with_recursion: true)
    assert_received {:email, mail}
    assert mail.subject =~ "A form entry was held"
    assert mail.html_body =~ "CHALLENGE_HOSTNAMES"
    assert mail.html_body =~ ctx.form.slug
    refute mail.html_body =~ @visitor
    refute mail.html_body =~ @ip
  end

  test "a site that turned the kind off records the event and raises nothing", ctx do
    CMS.save_site_security_alerts!(%{disabled_kinds: ["form_held_wrong_host"]},
      actor: ctx.admin,
      tenant: KilnCMS.Accounts.default_org_id()
    )

    assert {:ok, _} = submit(ctx.form, "wrong-host")
    assert [_event] = held_events()
    SecurityAlerts.deliver()
    assert deliveries() == []
  end

  test "the kind is a site kind, on by default, and a webhook event" do
    assert :form_held_wrong_host in Alerts.site_kinds()
    refute :form_held_wrong_host in Alerts.platform_kinds()
    refute "form_held_wrong_host" in Alerts.default_disabled_kinds()
    assert "security.form_held_wrong_host" in Alerts.webhook_events()
    assert Alerts.event_types(:form_held_wrong_host) == [:form_entry_held_wrong_host]

    assert Alerts.classify(%{type: :form_entry_held_wrong_host, metadata: %{}}) ==
             [{:form_held_wrong_host, :site}]
  end
end
