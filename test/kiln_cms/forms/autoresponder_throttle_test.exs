defmodule KilnCMS.Forms.AutoresponderThrottleTest do
  @moduledoc """
  The per-address budget (`KilnCMS.Forms.AutoresponderThrottle`) and the
  hourly ceilings (`KilnCMS.Mail.AnonymousCeiling`, purpose
  `:form_autoresponder`) on a public form's autoresponder, as
  `KilnCMS.Forms.submit/3` charges them.

  A refusal skips the autoresponder and nothing else: the submission, the
  site's notification and the webhook go ahead.

  Not `async: true`: the ceilings are switched on through application config,
  and the instance-wide window is one counter row.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.AnonymousCeilingFixtures
  alias KilnCMS.CMS
  alias KilnCMS.Forms
  alias KilnCMS.Forms.AutoresponderThrottle
  alias KilnCMS.Forms.AutoresponderWorker
  alias KilnCMS.Forms.NotificationWorker
  alias KilnCMS.Mail.AnonymousCeiling

  # Each withheld mail logs; not what is asserted here.
  @moduletag :capture_log

  setup do
    admin = KilnCMS.FormFixtures.admin()

    CMS.create_webhook_endpoint!(
      %{url: "https://example.test/hook", events: ["form.submitted"]},
      actor: admin
    )

    form = KilnCMS.FormFixtures.form!(%{notify_email: "team@example.com"}, actor: admin)

    # For the spam-scored submission's link density.
    CMS.create_form_field!(
      %{form_id: form.id, name: "message", label: "Message", field_type: :text, position: 1},
      actor: admin
    )

    CMS.update_form!(
      CMS.get_form!(form.id, authorize?: false),
      %{
        autoresponder_enabled: true,
        autoresponder_subject: "Thanks",
        autoresponder_body: "We got it."
      },
      actor: admin
    )

    %{form: Forms.get_active(form.slug)}
  end

  defp email_for(name), do: "auto-#{name}-#{System.unique_integer([:positive])}@example.com"

  defp submit(form, email), do: Forms.submit(form, %{"email" => email})

  defp autoresponders, do: length(all_enqueued(worker: AutoresponderWorker))
  defp notifications, do: length(all_enqueued(worker: NotificationWorker))
  defp webhooks, do: length(CMS.recent_webhook_deliveries!(authorize?: false))

  defp site_count(org_id) do
    %{site: bucket, window: window} = AnonymousCeiling.buckets(:form_autoresponder)
    ThrottleStore.peek(bucket, org_id, window)
  end

  defp address_counts(org_id, email) do
    %{short: {short, short_window}, day: {day, day_window}} = AutoresponderThrottle.buckets()
    key = AutoresponderThrottle.key(org_id, email)
    {ThrottleStore.peek(short, key, short_window), ThrottleStore.peek(day, key, day_window)}
  end

  describe "the per-address budget" do
    test "repeat submissions with one address get one autoresponder, and every one is stored and notified",
         %{form: form} do
      email = email_for("repeat")

      for _ <- 1..4, do: assert({:ok, %{status: :new}} = submit(form, email))

      assert autoresponders() == 1
      assert notifications() == 4
      assert webhooks() == 4
    end

    test "case, a +tag, the root dot and Gmail's dots spend one mailbox's budget", %{form: form} do
      n = System.unique_integer([:positive])

      for email <- [
            "auto.gmail.#{n}@gmail.com",
            "AUTO.GMAIL.#{n}+x@gmail.com",
            "autogmail#{n}@googlemail.com"
          ],
          do: {:ok, _} = submit(form, email)

      assert autoresponders() == 1
    end

    test "past the ten minutes, at most five a day", %{form: form} do
      email = email_for("daily")

      for _ <- 1..7 do
        :ok = AutoresponderThrottle.forget_cooldown(form.org_id, email)
        {:ok, _} = submit(form, email)
      end

      assert autoresponders() == 5
    end

    test "another address is unaffected", %{form: form} do
      first = email_for("first")
      {:ok, _} = submit(form, first)
      {:ok, _} = submit(form, first)
      {:ok, _} = submit(form, email_for("second"))

      assert autoresponders() == 2
    end

    test "a refusal emits telemetry with scope :address", %{form: form} do
      ref = make_ref()
      parent = self()
      id = "autoresponder-throttle-test-#{inspect(ref)}"

      :telemetry.attach(
        id,
        [:kiln_cms, :anonymous_mail, :withheld],
        fn _event, measurements, metadata, _ -> send(parent, {ref, measurements, metadata}) end,
        nil
      )

      on_exit(fn -> :telemetry.detach(id) end)

      email = email_for("telemetry")
      {:ok, _} = submit(form, email)
      refute_received {^ref, _, _}

      {:ok, _} = submit(form, email)
      assert_received {^ref, %{count: 1}, %{purpose: :form_autoresponder, scope: :address}}
    end
  end

  describe "the hourly ceilings" do
    test "past the site's ceiling, only the autoresponder is withheld", %{form: form} do
      AnonymousCeilingFixtures.enable!(site_hourly: 3)

      for i <- 1..5, do: assert({:ok, %{status: :new}} = submit(form, email_for("site-#{i}")))

      assert autoresponders() == 3
      assert notifications() == 5
      assert webhooks() == 5
    end

    test "a withheld autoresponder hands its address budget back", %{form: form} do
      AnonymousCeilingFixtures.enable!(site_hourly: 1)
      {:ok, _} = submit(form, email_for("filler"))

      email = email_for("owner")
      {:ok, _} = submit(form, email)

      assert autoresponders() == 1
      assert address_counts(form.org_id, email) == {0, 0}
    end

    test "is its own pool: a full newsletter ceiling withholds no autoresponder", %{form: form} do
      AnonymousCeilingFixtures.enable!(site_hourly: 1)
      %{site: bucket, window: window} = AnonymousCeiling.buckets(:newsletter)
      {:allow, _} = ThrottleStore.hit(bucket, form.org_id, window, 10, 1)

      {:ok, _} = submit(form, email_for("pool"))

      assert autoresponders() == 1
    end

    test "a submission scored as spam charges neither budget", %{form: form} do
      AnonymousCeilingFixtures.enable!()
      email = email_for("spam")

      assert {:ok, %{status: :spam}} =
               Forms.submit(form, %{
                 "email" => email,
                 "message" => "Buy now http://a.co http://b.co http://c.co",
                 Forms.rendered_at_field() => Forms.rendered_at_token()
               })

      assert autoresponders() == 0
      assert site_count(form.org_id) == 0
      assert address_counts(form.org_id, email) == {0, 0}
    end
  end
end
