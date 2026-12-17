defmodule KilnCMS.Webhooks.RedeliveryTest do
  @moduledoc """
  "Redeliver failed since" (#2584): an endpoint's failed deliveries sent again
  in one go, after an auto-disable — admin-only, bounded, never twice, and
  never a body something later superseded.
  """
  # async: false — one test sets the cap in app env, which the webhooks
  # screen's tests read too.
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  import KilnCMS.PostureFixtures, only: [user: 1, member!: 3]

  alias KilnCMS.CMS
  alias KilnCMS.CMS.{WebhookDelivery, WebhookEndpoint}
  alias KilnCMS.Webhooks.DeliveryWorker

  @moduletag :capture_log

  setup do
    org = site()
    admin = user(:viewer) |> member!(org, :admin)
    %{org: org, admin: admin, endpoint: endpoint(org), since: ago(3600)}
  end

  defp site do
    Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
      name: "Redelivery Site",
      slug: "redeliver-#{System.unique_integer([:positive])}",
      status: :active
    })
  end

  defp endpoint(org, attrs \\ %{}) do
    Ash.Seed.seed!(
      WebhookEndpoint,
      Map.merge(
        %{
          url: "https://hooks.test/#{System.unique_integer([:positive])}",
          secret_encrypted: KilnCMS.Keys.Vault.encrypt("s3cret-s3cret-s3cret"),
          events: ["page.updated", "page.unpublished"],
          active: true
        },
        attrs
      ),
      tenant: org.id
    )
  end

  defp ago(seconds), do: DateTime.add(DateTime.utc_now(), -seconds, :second)

  # A ledger row as the pipeline leaves it: `at` seconds ago. A document
  # event's document is on the delivery path (it has a fired artifact)
  # unless `withdrawn: true`.
  defp delivery(ctx, event, doc_id, status, at, attrs \\ %{}) do
    {withdrawn?, attrs} = Map.pop(attrs, :withdrawn, false)

    if doc_id && !withdrawn? && event in ~w(page.published page.updated page.restored),
      do: fired!(ctx, doc_id)

    Ash.Seed.seed!(
      WebhookDelivery,
      Map.merge(
        %{
          endpoint_id: ctx.endpoint.id,
          endpoint_url: ctx.endpoint.url,
          event: event,
          payload: %{"id" => doc_id, "state" => "published"},
          status: status,
          attempts: 5,
          inserted_at: ago(at),
          updated_at: ago(at),
          failed_at: if(status == :failed, do: ago(at - 1))
        },
        attrs
      ),
      tenant: ctx.org.id
    )
  end

  defp redeliver(ctx, actor \\ nil, opts \\ []) do
    CMS.redeliver_failed_webhook_deliveries(
      Keyword.get(opts, :endpoint_id, ctx.endpoint.id),
      Keyword.get(opts, :since, ctx.since),
      actor: actor || ctx.admin,
      tenant: Keyword.get(opts, :tenant, ctx.org.id)
    )
  end

  # The resent ledger rows in the order they will go out.
  defp resent_ids do
    for %{args: %{"delivery_id" => id}} <- queued() do
      CMS.get_webhook_delivery!(id, authorize?: false)
    end
  end

  defp queued,
    do: Enum.sort_by(all_enqueued(worker: DeliveryWorker), & &1.scheduled_at, DateTime)

  test "sends each failed delivery since the time again, through the row's own path", ctx do
    a = delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, 600)
    b = delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, 300)
    _too_old = delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, 7200)
    _delivered = delivery(ctx, "page.updated", Ecto.UUID.generate(), :succeeded, 200)
    _ping = delivery(ctx, "ping", nil, :failed, 100, %{payload: %{}})

    assert {:ok, %{queued: 2, more: false}} = redeliver(ctx)

    resent = resent_ids()
    # New ledger rows with the same endpoint, event and payload, oldest first.
    assert Enum.map(resent, &{&1.event, &1.payload}) == [
             {a.event, a.payload},
             {b.event, b.payload}
           ]

    assert Enum.all?(resent, &(&1.status == :pending and &1.endpoint_id == ctx.endpoint.id))
    refute Enum.any?(resent, &(&1.id in [a.id, b.id]))

    # Spaced out, so a rate-limiting receiver is not handed the batch at once.
    [first, second] = queued()
    assert DateTime.diff(second.scheduled_at, first.scheduled_at) >= 1

    # Stamped: a second run sends nothing.
    assert Enum.all?([a, b], &CMS.get_webhook_delivery!(&1.id, authorize?: false).redelivered_at)
    assert {:ok, %{queued: 0, more: false}} = redeliver(ctx)
    assert length(all_enqueued(worker: DeliveryWorker)) == 2
  end

  test "a later delivery of the same document supersedes a failed one", ctx do
    withdrawn = Ecto.UUID.generate()
    edited_twice = Ecto.UUID.generate()

    # The update failed, then the unpublish reached the receiver: sending the
    # update now would put the withdrawn body back.
    delivery(ctx, "page.updated", withdrawn, :failed, 900)

    delivery(ctx, "page.unpublished", withdrawn, :succeeded, 800, %{payload: %{"id" => withdrawn}})

    # Two failed updates of one document: only the newer goes.
    _older = delivery(ctx, "page.updated", edited_twice, :failed, 700)
    newer = delivery(ctx, "page.updated", edited_twice, :failed, 600)

    assert {:ok, %{queued: 1}} = redeliver(ctx)
    assert [%{payload: payload}] = resent_ids()
    assert payload == newer.payload
  end

  test "a body withdrawn while the endpoint was off is not sent again", ctx do
    # Switched off by hand: no retraction row was written for this endpoint
    # when the document was unpublished. Only a document that still has a
    # fired artifact gets its body sent again.
    withdrawn = Ecto.UUID.generate()
    live = Ecto.UUID.generate()
    delivery(ctx, "page.updated", withdrawn, :failed, 600, %{withdrawn: true})
    kept = delivery(ctx, "page.updated", live, :failed, 500)
    retraction = delivery(ctx, "page.unpublished", Ecto.UUID.generate(), :failed, 400)
    domain = delivery(ctx, "release.published", Ecto.UUID.generate(), :failed, 300)

    assert {:ok, %{queued: 3}} = redeliver(ctx)
    sent = Enum.map(resent_ids(), &{&1.event, &1.payload})

    assert sent == [
             {kept.event, kept.payload},
             {retraction.event, retraction.payload},
             {domain.event, domain.payload}
           ]
  end

  defp fired!(ctx, document_id) do
    Ash.Seed.seed!(
      KilnCMS.Firing.PublishedArtifact,
      %{
        document_type: :page,
        document_id: document_id,
        surface: :json,
        body: %{},
        fired_at: DateTime.utc_now()
      },
      tenant: ctx.org.id
    )
  rescue
    # Fired already: a second row of the same document.
    Ash.Error.Invalid -> :ok
  end

  test "at most the cap per run, and it says more remain", ctx do
    previous = Application.get_env(:kiln_cms, KilnCMS.Webhooks.Redelivery)
    Application.put_env(:kiln_cms, KilnCMS.Webhooks.Redelivery, cap: 2)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, KilnCMS.Webhooks.Redelivery, previous),
        else: Application.delete_env(:kiln_cms, KilnCMS.Webhooks.Redelivery)
    end)

    for at <- [500, 400, 300],
        do: delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, at)

    assert {:ok, %{queued: 2, more: true}} = redeliver(ctx)
    assert {:ok, %{queued: 1, more: false}} = redeliver(ctx)
  end

  test "a disabled endpoint is refused: its deliveries would not be sent", ctx do
    ctx = %{ctx | endpoint: endpoint(ctx.org, %{active: false})}
    delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, 300)

    assert {:error, _} = redeliver(ctx)
    assert all_enqueued(worker: DeliveryWorker) == []
  end

  describe "who may" do
    setup ctx do
      %{failed: delivery(ctx, "page.updated", Ecto.UUID.generate(), :failed, 300)}
    end

    for role <- [:editor, :viewer] do
      test "an #{role} of the site is refused", ctx do
        actor = user(:viewer) |> member!(ctx.org, unquote(role))

        assert {:error, %Ash.Error.Forbidden{}} = redeliver(ctx, actor)

        refute CMS.can_redeliver_failed_webhook_deliveries?(actor, ctx.endpoint.id, ctx.since,
                 tenant: ctx.org.id
               )

        assert all_enqueued(worker: DeliveryWorker) == []
      end
    end

    test "an admin of another site reaches nothing here", ctx do
      other = site()
      outsider = user(:viewer) |> member!(other, :admin)

      # In this site: not theirs. In theirs: the endpoint id names nothing.
      assert {:error, %Ash.Error.Forbidden{}} = redeliver(ctx, outsider)
      assert {:error, _} = redeliver(ctx, outsider, tenant: other.id)
      assert all_enqueued(worker: DeliveryWorker) == []
    end

    test "no tenant is refused rather than read across sites", ctx do
      assert {:error, _} = redeliver(ctx, ctx.admin, tenant: nil)
      assert all_enqueued(worker: DeliveryWorker) == []
    end

    test "a system caller is refused", ctx do
      assert {:error, %Ash.Error.Forbidden{}} =
               redeliver(ctx, KilnCMS.Webhooks.system())

      assert all_enqueued(worker: DeliveryWorker) == []
    end
  end
end
