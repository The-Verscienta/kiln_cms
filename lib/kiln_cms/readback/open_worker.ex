defmodule KilnCMS.Readback.OpenWorker do
  @moduledoc """
  Opens a transition's read-back checks from a job (#3951), for a dispatch that
  happened inside a transaction `KilnCMS.AfterCommit` could not wait out
  (`KilnCMS.Readback.open/5`). The job commits or rolls back with it, as the
  webhook deliveries beside it do.
  """
  use Oban.Worker, queue: :readback, max_attempts: 3

  alias KilnCMS.Readback

  @kinds %{"publish" => :publish, "update" => :update, "withdraw" => :withdraw}

  @doc "Queue the opening `KilnCMS.Readback.open/5` put together."
  @spec enqueue(map()) :: Oban.Job.t()
  def enqueue(opening), do: opening |> new() |> Oban.insert!()

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"transition" => transition} = args}) do
    {:ok, revision, 0} = DateTime.from_iso8601(transition["revision"])
    {:ok, transitioned_at, 0} = DateTime.from_iso8601(args["transitioned_at"])

    Readback.open_now(%{
      event: args["event"],
      org_id: args["org_id"],
      delivery_ids: args["delivery_ids"],
      propagation_id: args["propagation_id"],
      transitioned_at: transitioned_at,
      transition: %{
        kind: Map.fetch!(@kinds, transition["kind"]),
        document_id: transition["document_id"],
        revision: revision,
        slug: transition["slug"],
        locale: transition["locale"],
        public?: transition["public?"],
        folded?: transition["folded?"]
      }
    })
  end
end
