defmodule KilnCMS.Backups.Destination.Sftp.HostKeyAlert do
  @moduledoc """
  What a changed SFTP host key raises (#2222, ADR 0079): an instance
  security event, `backup_destination_host_key_mismatch`, and the platform
  security alert `backup_host_key_changed` to every platform admin, since a
  key that changed can mean someone is between Kiln and the server.

  At most once per destination per hour, across the cluster: the first call
  to see a mismatch claims it (`KilnCMS.Accounts.ThrottleStore.hit/5` with a
  limit of one, the claim-first shape of `KilnCMS.Security.ScannerGuard`),
  so a step that retries, or a retention pass on another node, doesn't
  write the log full. The alert's window (`KilnCMS.Security.AlertGate`) is
  claimed per destination, scope `"backup_destination:<id>"` (#3201), so a
  second server whose key changes inside the same window raises an alert of
  its own, naming it, instead of finding the window taken.

  Best-effort: the destination fails permanently whatever happens here, and
  a failure to record is logged, never raised into the call.

  Unlike every other instance event this one has no person behind it: it is
  the server's act, so it has no actor and no address.

  `refused/2` stamps the refusal on the destination (#3427) on every
  mismatch, outside the hourly claim: retention needs the latest one to
  stop treating two nested SFTP destinations as proven distinct. One that
  can't be written is kept on this node (`Sftp.PendingRefusals`, #3767), and
  retention stamps it with `flush_refusals/0` before it prunes anything.
  """

  require Logger

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Backups
  alias KilnCMS.Backups.Destination.Sftp.PendingRefusals
  alias KilnCMS.Backups.Redact
  alias KilnCMS.Repo
  alias KilnCMS.Security.{AlertGate, Alerts, Recorder}

  @bucket "backup_host_key_mismatch"
  @every :timer.hours(1)

  @doc "The platform alert kind a changed host key raises."
  @spec kind() :: :backup_host_key_changed
  def kind, do: :backup_host_key_changed

  @doc """
  Records that destination `id`, of `kind`, was offered `offered` while
  trusting `trusted` (fingerprints). `:ok` whether it wrote, was already
  claimed this hour, or failed (logged).
  """
  @spec mismatch(String.t() | nil, String.t(), String.t(), String.t()) :: :ok
  def mismatch(nil, _kind, _offered, _trusted), do: :ok

  def mismatch(id, kind, offered, trusted) when is_binary(id) do
    case ThrottleStore.hit(@bucket, id, @every, 1) do
      {:allow, 1} -> record(id, kind, offered, trusted)
      _claimed -> :ok
    end
  rescue
    error -> failed(error)
  catch
    :exit, reason -> failed(reason)
  end

  @doc """
  Stamps destination `id`'s `host_key_refused_at` (#3427), as the
  `:backups` system actor, while it still trusts `trusted` (a fingerprint).
  On every refused contact, never throttled. `:ok` whether it wrote, the
  row trusts another key or is gone, or the write failed (logged).

  The refusal is kept in `Sftp.PendingRefusals` before the first database
  call and dropped once there is nothing left to stamp (#3767), so one that
  fails here, or whose process is killed on the way, waits for
  `flush_refusals/0`.
  """
  @spec refused(String.t() | nil, String.t()) :: :ok
  def refused(nil, _trusted), do: :ok

  def refused(id, trusted) when is_binary(id) and is_binary(trusted) do
    at = DateTime.utc_now()
    PendingRefusals.keep(id, trusted, at)

    with {:error, error} <- stamp(id, trusted, at), do: refused_failed(error)
  end

  @doc """
  Stamps every refusal this node still keeps (#3767), each with the time it
  was met. `:ok` when none is left to stamp; `{:error, kind}`, an error's
  module or an exit's reason, at the first that can't be written, which stays
  kept. Never raises. `KilnCMS.Backups.Retention` calls it before it reads the
  rows it decides from, and prunes nothing on an error.
  """
  @spec flush_refusals() :: :ok | {:error, term()}
  def flush_refusals do
    Enum.reduce_while(PendingRefusals.all(), :ok, fn {id, trusted, at}, :ok ->
      case stamp(id, trusted, at) do
        :ok ->
          {:cont, :ok}

        {:error, error} ->
          refused_failed(error)
          {:halt, {:error, error_kind(error)}}
      end
    end)
  end

  @doc """
  `rows` (stored destinations, or anything shaped as
  `KilnCMS.Backups.Retention.prune_blocker/3` takes them) with the refusals
  this node still keeps on them (#3767): `host_key_refused_at` is the later
  of the stored one and a kept one of the key the row trusts. Writes
  nothing, so a decision made from the result counts a refusal whether or
  not its stamp could be written. `pending` is what is kept now, or
  `PendingRefusals.all/0` as read earlier.
  """
  @spec with_pending([map()], [PendingRefusals.refusal()]) :: [map()]
  def with_pending(rows, pending \\ PendingRefusals.all()) when is_list(rows) do
    case pending do
      [] -> rows
      pending -> Enum.map(rows, &refused_row(&1, pending))
    end
  end

  defp refused_row(%{id: id, host_key: %{"fingerprint" => trusted}} = row, pending) do
    stored = Map.get(row, :host_key_refused_at)

    case for {^id, ^trusted, at} <- pending, do: at do
      [] -> row
      kept -> Map.put(row, :host_key_refused_at, latest(kept, stored))
    end
  end

  defp refused_row(row, _pending), do: row

  defp latest(kept, nil), do: Enum.max(kept, DateTime)
  defp latest(kept, stored), do: Enum.max([stored | kept], DateTime)

  # `:ok` once the row says so or there is nothing to stamp: it is gone,
  # trusts another key, or holds a later refusal. The refusal is then no
  # longer pending.
  defp stamp(id, trusted, at) do
    with {:ok, %{} = row} <-
           Backups.get_backup_destination(id, actor: Backups.system(), authorize_with: :error),
         {:ok, _row} <-
           Backups.record_backup_destination_host_key_refused(row, trusted, %{refused_at: at},
             actor: Backups.system()
           ) do
      PendingRefusals.drop(id, trusted, at)
    else
      {:ok, nil} ->
        PendingRefusals.drop(id, trusted, at)

      {:error, error} ->
        if stale?(error), do: PendingRefusals.drop(id, trusted, at), else: {:error, error}
    end
  rescue
    error -> {:error, error}
  catch
    :exit, reason -> {:error, reason}
  end

  # Re-trusted since the contact began (that key's proof stands), or a later
  # refusal is already stored.
  defp stale?(%Ash.Error.Invalid{errors: errors}),
    do: Enum.any?(errors, &match?(%Ash.Error.Changes.StaleRecord{}, &1))

  defp stale?(_error), do: false

  defp refused_failed(error) do
    Logger.error(
      "Backups: an SFTP host key refusal was not stamped (#{inspect(error_kind(error))})"
    )

    :ok
  end

  defp record(id, kind, offered, trusted) do
    metadata = %{
      "name" => name(id),
      "kind" => kind,
      "offered_fingerprint" => offered,
      "trusted_fingerprint" => trusted
    }

    result =
      Repo.transaction(fn ->
        case Recorder.record(:backup_destination_host_key_mismatch,
               scope: :instance,
               user: nil,
               target_type: "backup_destination",
               target_id: id,
               metadata: metadata
             ) do
          {:ok, event} ->
            alert(id, metadata["name"])
            event

          {:error, error} ->
            Repo.rollback(error)

          :skipped ->
            Repo.rollback(:skipped)
        end
      end)

    case result do
      {:ok, _event} -> :ok
      {:error, error} -> failed(error)
    end
  end

  # In the event's transaction, as `KilnCMS.Security.Changes.RaiseAlert`
  # claims one: a rolled-back event leaves no alert. The event lives in the
  # instance log, which an alert's delivery doesn't read, so none is named;
  # the destination's name rides on the claim instead, and the alert links
  # to the instance log. Scoped to the destination (#3201): the event's own
  # hourly claim already bounds how many one destination raises, and a
  # shared "platform" window would swallow a second destination's alert,
  # which no summary names either (its count reads the audit log, not the
  # instance log).
  defp alert(id, name) do
    if Alerts.enabled?() do
      AlertGate.claim(scope(id), kind(), :platform, Accounts.default_org_id(), nil,
        details: if(is_binary(name), do: %{"destination" => Redact.text(name)}, else: %{})
      )
    end

    :ok
  end

  @doc """
  The alert window's scope for destination `id`: one window per destination
  (#3201), never the shared `"platform"` one.
  """
  @spec scope(String.t()) :: String.t()
  def scope(id) when is_binary(id), do: "backup_destination:" <> id

  # The name the admin gave it, read as the pipeline's own actor.
  defp name(id) do
    case Backups.get_backup_destination(id, actor: Backups.system(), authorize_with: :error) do
      {:ok, %{name: name}} -> name
      _gone_or_refused -> nil
    end
  end

  defp failed(error) do
    Logger.error(
      "Backups: an SFTP host key mismatch was not recorded (#{inspect(error_kind(error))})"
    )

    :ok
  end

  defp error_kind(%{__struct__: module}), do: module
  defp error_kind(other), do: other
end
