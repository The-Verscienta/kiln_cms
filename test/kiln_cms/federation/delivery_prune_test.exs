defmodule KilnCMS.Federation.DeliveryPruneTest do
  @moduledoc """
  The nightly prune of the fediverse delivery log (#4057), run as its trigger
  runs it: scheduler, queue and worker. The resource had no policy bypass for
  AshOban, so the scheduler read no rows and nothing was ever deleted.

  `async: false`: the trigger is drained in this process.
  """
  use KilnCMS.DataCase, async: false
  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.Accounts
  alias KilnCMS.Federation
  alias KilnCMS.Federation.Delivery
  alias KilnCMS.OrganizeFixtures
  alias KilnCMS.PostureFixtures

  defp org_id, do: Accounts.default_org_id()

  defp delivery!(org_id, days_old, attrs \\ %{}) do
    Ash.Seed.seed!(
      Delivery,
      Map.merge(
        %{
          org_id: org_id,
          inbox_uri: "https://remote.example/inbox",
          activity_type: :create,
          activity: %{"type" => "Create"},
          inserted_at: DateTime.add(DateTime.utc_now(), -days_old, :day)
        },
        attrs
      ),
      tenant: org_id
    )
  end

  defp kept(org_id) do
    [authorize?: false, tenant: org_id]
    |> Federation.list_federation_deliveries!()
    |> MapSet.new(& &1.id)
  end

  defp prune do
    AshOban.schedule_and_run_triggers({Delivery, :prune_deliveries},
      drain_queues?: true,
      with_recursion: true,
      with_scheduled: true
    )
  end

  test "deletes the rows past 30 days in every organization, and no other" do
    sites =
      for org <- [org_id(), OrganizeFixtures.org!().id] do
        aged =
          for state <- [:pending, :delivered, :failed], do: delivery!(org, 31, %{state: state})

        {org, aged, delivery!(org, 29)}
      end

    assert %{failure: 0, discard: 0, cancelled: 0} = prune()

    for {org, aged, recent} <- sites do
      kept = kept(org)
      for row <- aged, do: refute(row.id in kept, "a #{row.state} row was kept")
      assert recent.id in kept
    end
  end

  # Oban runs 0 first. AshOban's own jobs default to 2 and 3, and the triggers
  # that deliver security alerts share this queue.
  test "its jobs wait behind everything else on the default queue" do
    delivery!(org_id(), 31)
    AshOban.schedule(Delivery, :prune_deliveries)
    Oban.drain_queue(queue: :default, with_limit: 1)

    assert [%{priority: 9, queue: "default"}] =
             all_enqueued(worker: Delivery.Workers.PruneDeliveries)
  end

  test "the trigger's grant is the trigger's alone" do
    row = delivery!(org_id(), 31)
    elsewhere = OrganizeFixtures.org!()

    outsider =
      :viewer |> PostureFixtures.user() |> PostureFixtures.member!(elsewhere, :admin)

    opts = [tenant: org_id()]

    for {who, actor} <- [
          editor: PostureFixtures.user(:editor),
          viewer: PostureFixtures.user(:viewer),
          outsider: outsider,
          anonymous: nil,
          system: Federation.system()
        ] do
      refute Ash.can?({row, :destroy}, actor, opts), "#{who} may delete a delivery"
    end

    for {who, actor} <- [
          viewer: PostureFixtures.user(:viewer),
          outsider: outsider,
          anonymous: nil
        ] do
      rows =
        case Federation.list_federation_deliveries([actor: actor] ++ opts) do
          {:ok, rows} -> rows
          {:error, %Ash.Error.Forbidden{}} -> []
        end

      assert rows == [], "#{who} may read deliveries"
    end

    assert Ash.can?({row, :destroy}, PostureFixtures.user(:admin), opts)
  end
end
