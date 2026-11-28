defmodule KilnCMS.Test.SecurityAlerts do
  @moduledoc """
  Helpers for tests of security alerts (#2245).

  Alerts are off for the suite (`config/test.exs`: a claim takes a row lock on
  its window, and sandboxed tests would wait on each other's). `enable/0` turns
  them on for one test — `Application.put_env`, so only from an
  `async: false` module — and puts the setting back when the test exits.
  """
  import ExUnit.Callbacks, only: [on_exit: 1]

  alias KilnCMS.Repo

  @doc "Turn alerts on for the calling test. `async: false` modules only."
  @spec enable() :: :ok
  def enable do
    previous = Application.get_env(:kiln_cms, KilnCMS.Security.Alerts)
    Application.put_env(:kiln_cms, KilnCMS.Security.Alerts, enabled: true)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:kiln_cms, KilnCMS.Security.Alerts, previous),
        else: Application.delete_env(:kiln_cms, KilnCMS.Security.Alerts)
    end)
  end

  @doc "Run the alert delivery triggers (`:deliver_alert`, `:deliver_summary`) to completion."
  @spec deliver() :: term()
  def deliver do
    AshOban.schedule_and_run_triggers(KilnCMS.Security.AlertDispatch,
      drain_queues?: true,
      with_recursion: true,
      with_scheduled: true
    )
  end

  @doc "Every dispatch row, oldest first, as string-keyed maps (raw: nobody may read them)."
  @spec dispatches() :: [map()]
  def dispatches do
    %{rows: rows, columns: columns} =
      Repo.query!("SELECT * FROM security_alert_dispatches ORDER BY inserted_at, id")

    Enum.map(rows, fn row ->
      columns
      |> Enum.zip(row)
      |> Map.new(fn
        {key, <<_::binary-size(16)>> = uuid} when key in ~w(id org_id first_event_id) ->
          {key, Ecto.UUID.load!(uuid)}

        pair ->
          pair
      end)
    end)
  end

  @doc """
  Close a dispatch's window, so its summary is due: the window becomes
  `[now - 30 min, now - 2 min)`. Events recorded during the test are newer
  than that; `backdate_events/0` moves them inside it.
  """
  @spec close_window(String.t()) :: :ok
  def close_window(id) do
    Repo.query!(
      """
      UPDATE security_alert_dispatches
      SET window_started_at = (now() AT TIME ZONE 'UTC') - interval '30 minutes',
          window_ends_at = (now() AT TIME ZONE 'UTC') - interval '2 minutes'
      WHERE id = $1::text::uuid
      """,
      [id]
    )

    :ok
  end

  # v1.13.0's `:deliver_alert` and `:deliver_summary` `where`s, as SQL,
  # copied from `git show v1.13.0:lib/kiln_cms/security/alert_dispatch.ex`.
  # Not derived from this release's code: they are what an old node runs.
  @v1_13_deliver_alert """
  alert_sent_at IS NULL AND failed_at IS NULL
    AND inserted_at > (now() AT TIME ZONE 'UTC') - interval '1 day'
  """

  @v1_13_deliver_summary """
  channel != 'notice' AND alert_sent_at IS NOT NULL AND summary_sent_at IS NULL
    AND failed_at IS NULL
    AND window_ends_at < (now() AT TIME ZONE 'UTC') - interval '1 minute'
    AND window_ends_at > (now() AT TIME ZONE 'UTC') - interval '1 day'
  """

  @doc "v1.13.0's `:deliver_alert` trigger predicate, as SQL."
  @spec v1_13_deliver_alert() :: String.t()
  def v1_13_deliver_alert, do: @v1_13_deliver_alert

  @doc "v1.13.0's `:deliver_summary` trigger predicate, as SQL."
  @spec v1_13_deliver_summary() :: String.t()
  def v1_13_deliver_summary, do: @v1_13_deliver_summary

  @doc "Whether the dispatch `id` matches the SQL `predicate`."
  @spec matches?(String.t(), String.t()) :: boolean()
  def matches?(predicate, id) do
    %{rows: [[count]]} =
      Repo.query!(
        "SELECT count(*) FROM security_alert_dispatches " <>
          "WHERE id = $1::text::uuid AND (#{predicate})",
        [id]
      )

    count == 1
  end

  @doc """
  A pending platform notice, written by the gate as a save or a sign-out
  writes one: `change` is `"platform_kind_disabled"` (#2811) or
  `"all_sessions_revoked_everywhere"` (#3487). Returns its id.
  """
  @spec platform_notice!(String.t(), String.t() | nil) :: String.t()
  def platform_notice!(change \\ "platform_kind_disabled", actor_id \\ nil) do
    notice =
      case change do
        "platform_kind_disabled" -> %{kinds: ["api_key_rate_limited"]}
        "all_sessions_revoked_everywhere" -> %{count: 3}
      end

    {:ok, id} =
      Repo.transaction(fn ->
        KilnCMS.Security.AlertGate.insert_platform_notice!(
          Map.merge(notice, %{change: change, actor_id: actor_id})
        )
      end)

    id
  end

  @doc """
  A pending dispatch row on `channel` (a string, so one this release does
  not know can be written), shaped as the notice gate writes one, in the
  default org. Returns its id.
  """
  @spec insert_dispatch!(String.t()) :: String.t()
  def insert_dispatch!(channel) do
    %{rows: [[id]]} =
      Repo.query!(
        """
        INSERT INTO security_alert_dispatches
          (id, scope, kind, channel, org_id, window_index, window_started_at, window_ends_at,
           notice, expires_at, inserted_at)
        SELECT w.id, 'zz:' || w.id::text, 'alerts_silenced', $1::text, $2::text::uuid, 0,
               w.now, w.now, '{"change": "kind_disabled", "kinds": ["lockout"]}'::jsonb,
               w.now + interval '1 day', w.now
        FROM (SELECT gen_random_uuid() AS id, clock_timestamp() AT TIME ZONE 'UTC' AS now) AS w
        RETURNING id::text
        """,
        [channel, KilnCMS.Accounts.default_org_id()]
      )

    id
  end

  @doc "Move a dispatch's `inserted_at` back by `interval` (an SQL interval, say `'25 hours'`)."
  @spec backdate!(String.t(), String.t()) :: :ok
  def backdate!(id, interval) do
    Repo.query!(
      "UPDATE security_alert_dispatches SET inserted_at = inserted_at - $2::text::interval " <>
        "WHERE id = $1::text::uuid",
      [id, interval]
    )

    :ok
  end

  @doc "Mark a dispatch failed, as `:mark_failed` would."
  @spec mark_failed!(String.t()) :: :ok
  def mark_failed!(id) do
    Repo.query!(
      "UPDATE security_alert_dispatches SET failed_at = now() WHERE id = $1::text::uuid",
      [id]
    )

    :ok
  end

  @doc "Move every audit event 10 minutes back: inside a `close_window/1` window."
  @spec backdate_events() :: :ok
  def backdate_events do
    Repo.query!("UPDATE security_events SET inserted_at = inserted_at - interval '10 minutes'")
    :ok
  end
end
