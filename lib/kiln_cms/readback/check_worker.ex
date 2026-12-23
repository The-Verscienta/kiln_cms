defmodule KilnCMS.Readback.CheckWorker do
  @moduledoc """
  Looks at a consumer's page for one read-back check, again and again until it
  is right or the looks run out (#3951).

  Queued when the endpoint acknowledges the webhook
  (`KilnCMS.CMS.ReadbackCheck`'s `:acknowledge`). Ten looks over about two
  hours (`gaps/0`): a page rendered per request is right at the first, one that
  revalidates at the second or third, a static site after its rebuild.

  ## Before every look

  The target and the document are read again. An approval withdrawn, a template
  changed or a document that moved on ends the check as superseded, with no
  request made. The document is read once more after the answer, so one that
  moved during the fetch is not judged by a question nobody is asking any more.

  ## Snoozing, not failing

  "Not there yet" is an expected answer, so the job snoozes to its next look
  and is never retried for one; `max_attempts` covers crashes and an
  unreachable database. A host that is being paced (`KilnCMS.Readback.Throttle`)
  or a node with no outbound slot or socket to spare also snoozes, and that
  uses up no look: it says nothing about the page. Up to a limit
  (`@max_busy_hours`), past which the look is recorded as `:busy`, so a
  node that can never send the request still settles its checks.

  ## One job per check

  `unique`, in every state that still runs: the sweep
  (`KilnCMS.Readback.SweepWorker`) queues a check whose job was lost, and must
  not add a second one to a check whose job is only late.
  """
  use Oban.Worker,
    queue: :readback,
    max_attempts: 3,
    unique: [
      period: :infinity,
      keys: [:check_id],
      states: [:available, :scheduled, :executing, :retryable, :suspended]
    ]

  alias KilnCMS.CMS
  alias KilnCMS.Readback
  alias KilnCMS.Readback.Judge
  alias KilnCMS.Readback.Page
  alias KilnCMS.Readback.Throttle

  # Seconds from each look to the next.
  @gaps [15, 30, 60, 120, 300, 600, 900, 1_800, 3_600]
  @looks length(@gaps) + 1

  @busy_seconds 20
  @max_busy_hours 6

  @doc "Seconds between one look and the next."
  @spec gaps() :: [pos_integer()]
  def gaps, do: @gaps

  @doc """
  How many looks a check gets. One more when the last of them is the first to
  find the page gone, which takes a second look to count.
  """
  @spec looks() :: pos_integer()
  def looks, do: @looks

  @doc "Queue the next look of `check`, at its `next_look_at`."
  @spec enqueue(struct()) :: {:ok, Oban.Job.t()} | {:error, term()}
  def enqueue(check) do
    %{check_id: check.id, org_id: check.org_id}
    |> new(scheduled_at: check.next_look_at)
    |> Oban.insert()
  end

  # Above the fetch's own limit (`KilnCMS.Readback.Page.timeout_ms/0`), which is
  # the one that gives an answer.
  @impl Oban.Worker
  def timeout(_job), do: :timer.seconds(90)

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"check_id" => id, "org_id" => org_id}}) do
    case CMS.get_readback_check(id, [not_found_error?: false] ++ Readback.read_opts(org_id)) do
      {:ok, %{settled_at: nil, state: state} = check} when state != :waiting -> look(check)
      # Pruned, or settled meanwhile.
      {:ok, _finished} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  defp look(check) do
    cond do
      # A job that was stranded for a day: see `Readback.too_old?/1`.
      Readback.too_old?(check.acknowledged_at) -> Readback.expire(check)
      Readback.currency(check) == :moved_on -> supersede(check)
      true -> address(check)
    end
  end

  # No address could be told when the check opened, and none will be.
  defp address(%{url: nil} = check) do
    record(check, %{state: :unsupported, reason: :no_address, seen_revision: nil}, nil, true)
  end

  defp address(check) do
    case Throttle.check(URI.parse(check.url).host) do
      :ok -> fetch(check)
      {:error, {:rate_limited, ms}} -> {:snooze, seconds(ms + :rand.uniform(2_000))}
    end
  end

  defp fetch(check) do
    started_at = DateTime.utc_now()

    case Page.look(check.url) do
      :busy ->
        if busy_for_too_long?(check),
          do: judge(check, {:error, :busy}, started_at),
          else: {:snooze, @busy_seconds + :rand.uniform(@busy_seconds)}

      answer ->
        judge(check, answer, started_at)
    end
  end

  defp busy_for_too_long?(check),
    do: DateTime.diff(DateTime.utc_now(), check.acknowledged_at, :hour) >= @max_busy_hours

  defp judge(check, answer, started_at) do
    case Readback.currency(check) do
      :moved_on ->
        supersede(check)

      {:current, revision} ->
        facts = %{
          kind: check.kind,
          document_id: check.document_id,
          expected_revision: check.expected_revision,
          withdrawal_condition: check.withdrawal_condition,
          comparable?: check.comparable,
          current_revision: revision,
          proven?: Readback.proven?(check),
          gone_since: gone_since(check.observations),
          started_at: started_at
        }

        verdict = Judge.judge(facts, answer)
        record(check, verdict, status(answer), last?(check, verdict))
    end
  end

  defp status({:page, status, _markers}), do: status
  defp status({:error, _reason}), do: nil

  # When the page was first found gone, in the run of looks that found it so
  # and nothing else since: one that answered in between starts over.
  defp gone_since(observations) do
    observations
    |> Enum.reverse()
    |> Enum.take_while(&(&1.reason == :gone_once))
    |> List.last()
    |> case do
      nil -> nil
      first -> first.at
    end
  end

  defp last?(%{looks: looks}, %{reason: :gone_once}), do: looks + 1 > @looks
  defp last?(%{looks: looks}, _verdict), do: looks + 1 >= @looks

  defp record(check, verdict, status, final?) do
    delay = next_delay(check, verdict)

    observation = %{
      at: DateTime.utc_now(),
      state: verdict.state,
      reason: verdict.reason,
      http_status: status,
      seen_revision: verdict.seen_revision,
      queue_delay_ms: queue_delay(check)
    }

    attrs = %{
      observation: observation,
      final: final?,
      next_look_at: DateTime.add(DateTime.utc_now(), delay, :millisecond)
    }

    case CMS.record_readback_look(check, attrs, Readback.opts(check.org_id)) do
      {:ok, %{settled_at: nil}} -> {:snooze, seconds(delay)}
      {:ok, settled} -> Readback.report_settled(settled)
      {:error, error} -> if Readback.stale?(error), do: :ok, else: {:error, error}
    end
  end

  # The second look at a page that is gone comes far enough after the first to
  # count.
  defp next_delay(check, %{reason: :gone_once}),
    do: max(gap(check), Judge.confirm_after_seconds() + 1) |> Readback.jitter()

  defp next_delay(check, _verdict), do: check |> gap() |> Readback.jitter()

  defp gap(%{looks: looks}), do: Enum.at(@gaps, looks, List.last(@gaps))

  # From the plan to now: a busy queue or a paced host, not the consumer.
  defp queue_delay(%{next_look_at: %DateTime{} = planned}),
    do: max(DateTime.diff(DateTime.utc_now(), planned, :millisecond), 0)

  defp queue_delay(_check), do: nil

  # Rounded up: Oban snoozes in whole seconds, and takes 0 as "at once".
  defp seconds(ms), do: max(1, ceil(ms / 1_000))

  defp supersede(check), do: Readback.supersede(check)
end
