defmodule KilnCMS.Newsletter.SegmentDeletedTest do
  @moduledoc """
  A deleted segment never widens a campaign (#3586).

  `NewsletterSend.segment` is `on_delete: :nilify`, and the fan-out resolves
  recipients at job time, where a `nil` segment means every confirmed
  subscriber. A campaign queued to a segment that was deleted before its
  fan-out ran (by hand, or with its membership tier) used to go to everyone.
  The campaign now records the segment's name at create, and the fan-out
  fails it when the name is there and the id is not.
  """
  # async: false — the send/mail Oban workers run against the shared sandbox
  # connection, and publishing drains Oban in the test process.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts
  alias KilnCMS.Billing
  alias KilnCMS.CMS
  alias KilnCMS.Newsletter
  alias KilnCMS.Newsletter.MailWorker
  alias KilnCMS.Newsletter.SendWorker

  defp org_id, do: Accounts.default_org_id()

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "segdel-admin-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp slug, do: "segdel-#{System.unique_integer([:positive])}"

  defp published_post(actor, attrs \\ %{}) do
    post =
      CMS.create_post!(Map.merge(%{title: "Segdel #{slug()}", slug: slug()}, attrs),
        actor: actor
      )

    published = CMS.publish_post!(post, %{}, actor: actor)
    KilnCMS.DataCase.drain_oban()
    published
  end

  defp confirmed_subscriber(actor) do
    %{email: "segdel-sub-#{System.unique_integer([:positive])}@example.com"}
    |> Newsletter.subscribe!(actor: actor)
    |> Newsletter.confirm_subscriber!(actor: actor)
  end

  defp segment_with(actor, subscribers) do
    segment = Newsletter.create_segment!(%{name: "Insiders", slug: slug()}, actor: actor)

    for sub <- subscribers,
        do:
          Newsletter.add_to_segment!(%{segment_id: segment.id, subscriber_id: sub.id},
            actor: actor
          )

    segment
  end

  defp run(send),
    do: perform_job(SendWorker, %{"newsletter_send_id" => send.id, "org_id" => send.org_id})

  defp reload(send), do: Newsletter.get_send!(send.id, authorize?: false, tenant: send.org_id)

  defp newsletters do
    Stream.repeatedly(fn ->
      receive do
        {:email, email} -> email
      after
        0 -> nil
      end
    end)
    |> Enum.take_while(&(&1 != nil))
    |> Enum.filter(&Map.has_key?(&1.headers, "List-Unsubscribe"))
  end

  test "a campaign whose segment is deleted before fan-out mails nobody and fails" do
    actor = admin()
    member = confirmed_subscriber(actor)
    _outsider = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)
    assert send.segment_name == "Insiders"

    :ok = Newsletter.destroy_segment(segment, actor: actor)

    assert {:cancel, "segment deleted"} = run(send)
    refute_enqueued(worker: MailWorker)
    KilnCMS.DataCase.drain_oban()
    assert newsletters() == []

    send = reload(send)
    assert send.status == :failed
    assert send.failure_reason == "segment_deleted"
    assert send.segment_id == nil
    assert send.segment_name == "Insiders"
    assert send.total_recipients == 0

    # A second run (a retry, or a Lifeline rescue) still resolves nobody.
    assert {:cancel, "segment deleted"} = run(send)
    refute_enqueued(worker: MailWorker)
    assert reload(send).failure_reason == "segment_deleted"
  end

  test "deleting the membership tier fails a campaign queued to its segment" do
    actor = admin()
    gated = hd(CMS.Audiences.gated())

    # No Membership rows: `Billing.Membership` restricts deleting a tier that
    # has members, so the tier's segment is filled directly.
    tier =
      Billing.create_tier!(
        %{
          name: "Patrons",
          slug: slug(),
          audience: gated,
          provider_price_id: "price_#{System.unique_integer([:positive])}"
        },
        actor: actor,
        tenant: org_id()
      )

    segment =
      Newsletter.list_segments!(actor: actor, tenant: org_id())
      |> Enum.find(&(&1.tier_id == tier.id))

    member = confirmed_subscriber(actor)
    _outsider = confirmed_subscriber(actor)
    Newsletter.add_to_segment!(%{segment_id: segment.id, subscriber_id: member.id}, actor: actor)

    post = published_post(actor, %{audience: gated})
    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)

    :ok = Billing.destroy_tier(tier, actor: actor, tenant: org_id())

    assert {:ok, nil} =
             Newsletter.get_segment(segment.id,
               actor: actor,
               not_found_error?: false,
               tenant: org_id()
             )

    assert {:cancel, "segment deleted"} = run(send)
    refute_enqueued(worker: MailWorker)
    KilnCMS.DataCase.drain_oban()
    assert newsletters() == []

    send = reload(send)
    assert send.status == :failed
    assert send.failure_reason == "segment_deleted"
  end

  test "a retried :sending campaign whose segment is gone is failed as part-way" do
    actor = admin()
    member = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)

    # The first run crashed after stamping the recipients.
    {:ok, _} =
      Newsletter.mark_sending(send, %{total_recipients: 1},
        actor: Newsletter.system(),
        tenant: send.org_id
      )

    :ok = Newsletter.destroy_segment(segment, actor: actor)

    assert {:cancel, "segment deleted"} = run(send)
    refute_enqueued(worker: MailWorker)

    send = reload(send)
    assert send.status == :failed
    assert send.failure_reason == "segment_deleted_partway"
  end

  # Run `fun` once, in the worker's process, the moment its read of the
  # campaign returns: the job then carries on with a struct the row no longer
  # matches.
  defp after_campaign_read(fun, job) do
    id = {__MODULE__, make_ref()}

    :telemetry.attach(
      id,
      [:ash, :newsletter, :read, :stop],
      fn _event, _measurements, metadata, _config ->
        if metadata[:resource] == KilnCMS.Newsletter.NewsletterSend do
          :telemetry.detach(id)
          fun.()
        end
      end,
      nil
    )

    try do
      job.()
    after
      :telemetry.detach(id)
    end
  end

  test "a segment deleted after the campaign was read fails it, not 'sent to 0'" do
    actor = admin()
    member = confirmed_subscriber(actor)
    _outsider = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)

    # The job read the campaign with its segment still set; the segment is
    # deleted before the recipients are resolved, so they resolve to nobody.
    assert {:cancel, "segment deleted"} =
             after_campaign_read(
               fn -> :ok = Newsletter.destroy_segment(segment, actor: actor) end,
               fn -> run(send) end
             )

    refute_enqueued(worker: MailWorker)

    send = reload(send)
    assert send.status == :failed
    assert send.failure_reason == "segment_deleted"
    assert send.sent_at == nil
  end

  test "an empty segment that still exists is sent to nobody, as before" do
    actor = admin()
    member = confirmed_subscriber(actor)
    _outsider = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    # `send_as_newsletter/2` refuses an empty audience, so empty it after.
    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)
    Newsletter.unsubscribe_subscriber!(member, actor: actor)

    assert :ok = run(send)
    refute_enqueued(worker: MailWorker)

    send = reload(send)
    assert send.status == :sent
    assert send.total_recipients == 0
    assert send.failure_reason == nil
  end

  test "losing the compare-and-swap to a campaign that went out cancels, without retrying" do
    actor = admin()
    member = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)
    :ok = Newsletter.destroy_segment(segment, actor: actor)

    # The job read the campaign `:pending`; it is marked sent before the
    # job's write, so `mark_segment_gone` matches no row.
    log =
      ExUnit.CaptureLog.capture_log(fn ->
        assert {:cancel, "segment deleted"} =
                 after_campaign_read(
                   fn ->
                     {:ok, _} =
                       Newsletter.mark_sent(send,
                         actor: Newsletter.system(),
                         tenant: send.org_id
                       )
                   end,
                   fn -> run(send) end
                 )
      end)

    refute log =~ "will retry"
    refute_enqueued(worker: MailWorker)

    send = reload(send)
    assert send.status == :sent
    assert send.failure_reason == nil
  end

  test "a segment send still reaches only its members" do
    actor = admin()
    member = confirmed_subscriber(actor)
    outsider = confirmed_subscriber(actor)
    segment = segment_with(actor, [member])
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, segment_id: segment.id, actor: actor)
    assert :ok = run(send)

    assert_enqueued(worker: MailWorker, args: %{"subscriber_id" => member.id})
    refute_enqueued(worker: MailWorker, args: %{"subscriber_id" => outsider.id})

    send = reload(send)
    assert send.status == :sent
    assert send.failure_reason == nil
    assert send.total_recipients == 1
  end

  test "a send to everyone records no segment and reaches every confirmed subscriber" do
    actor = admin()
    a = confirmed_subscriber(actor)
    b = confirmed_subscriber(actor)
    post = published_post(actor)

    {:ok, send} = Newsletter.send_as_newsletter(post, actor: actor)
    assert send.segment_id == nil
    assert send.segment_name == nil

    assert :ok = run(send)
    assert_enqueued(worker: MailWorker, args: %{"subscriber_id" => a.id})
    assert_enqueued(worker: MailWorker, args: %{"subscriber_id" => b.id})
    assert reload(send).status == :sent
  end

  test "a campaign naming a segment must record the segment's name" do
    actor = admin()
    segment = segment_with(actor, [])

    assert {:error, %Ash.Error.Invalid{} = error} =
             Newsletter.create_send(
               %{
                 content_type: "post",
                 content_id: Ash.UUID.generate(),
                 subject: "No name",
                 segment_id: segment.id
               },
               actor: actor,
               tenant: org_id()
             )

    assert Enum.any?(error.errors, &(&1.field == :segment_name))
    assert Newsletter.list_sends!(actor: actor, tenant: org_id()) == []
  end
end
