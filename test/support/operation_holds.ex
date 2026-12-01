defmodule KilnCMS.Test.OperationHolds do
  @moduledoc """
  Fixtures for the backups held before an editor operation (#2228,
  `KilnCMS.Backups.OperationHold`): a hold walked to a status through the
  resource's own transitions, as the `:backups` system actor, and one put
  into a status this release doesn't know out of band.
  """
  import Ecto.Query, only: [from: 2]

  alias KilnCMS.Backups
  alias KilnCMS.Backups.{Artifact, Checksum, OperationHold}
  alias KilnCMS.Backups.Before.Keep
  alias KilnCMS.Repo

  @doc """
  A hold for `stamp` in `status`, walked there through the transitions.
  `attrs` go to `:open` (`operation:` defaults to `:empty_trash`). One hold
  has a stamp, ever, so `stamp` is a new one (`stamp!/0`) unless given. A
  hold that is (or was) `:running` has its token saved, as a claim saves it,
  but no `.keep` and no directory.
  """
  @spec hold!(atom(), String.t() | nil, map()) :: OperationHold.t()
  def hold!(status, stamp \\ nil, attrs \\ %{}) do
    stamp = stamp || stamp!()
    sys = [actor: Backups.system()]

    opened =
      Backups.open_backup_operation_hold!(Map.merge(%{operation: :empty_trash}, attrs), sys)

    walk(opened, status, stamp, sys)
  end

  defp walk(hold, :waiting, _stamp, _sys), do: hold

  defp walk(hold, :backup_failed, _stamp, sys),
    do: Backups.fail_backup_operation_hold_backup!(hold, %{error: "test"}, sys)

  defp walk(hold, :ready, stamp, sys),
    do: Backups.resolve_backup_operation_hold!(hold, %{stamp: stamp}, sys)

  defp walk(hold, :abandoned, stamp, sys),
    do: hold |> walk(:ready, stamp, sys) |> Backups.abandon_backup_operation_hold!(%{}, sys)

  defp walk(hold, :running, stamp, sys),
    do: hold |> walk(:ready, stamp, sys) |> token!() |> Backups.start_backup_operation_hold!(sys)

  defp walk(hold, :succeeded, stamp, sys),
    do: hold |> walk(:running, stamp, sys) |> Backups.succeed_backup_operation_hold!(sys)

  defp walk(hold, :operation_failed, stamp, sys) do
    hold
    |> walk(:running, stamp, sys)
    |> Backups.fail_backup_operation_hold!(%{error: "test"}, sys)
  end

  defp walk(hold, :released, stamp, _sys) do
    hold
    |> walk(:operation_failed, stamp, actor: Backups.system())
    |> Backups.release_backup_operation_hold!(actor: KilnCMS.Test.BackupSchedules.user(:admin))
  end

  @doc "A stamp no other call returned: seconds from a fixed time on."
  @spec stamp!() :: String.t()
  def stamp! do
    ~U[2026-01-01 00:00:00Z]
    |> DateTime.add(System.unique_integer([:positive, :monotonic]), :second)
    |> Artifact.stamp()
  end

  @doc "Save `hold`'s token, as a claim that began now does."
  @spec token!(OperationHold.t()) :: OperationHold.t()
  def token!(hold) do
    Backups.record_backup_operation_hold_keep!(
      hold,
      %{keep_token: Keep.token(:hold), claim_started_at: DateTime.utc_now()},
      actor: Backups.system()
    )
  end

  @doc """
  A `:ready` hold on `stamp`, its set in backup directory `dir_id`: a run
  with its files (`backup_set!/3`, which takes `opts`).
  """
  @spec ready!(String.t(), String.t(), keyword()) :: OperationHold.t()
  def ready!(dir_id, stamp, opts \\ []) do
    run = backup_set!(dir_id, stamp, opts)

    Backups.resolve_backup_operation_hold!(
      hold!(:waiting, nil, %{components: Keyword.get(opts, :components, [:db])}),
      %{stamp: stamp, dir_id: dir_id, run_id: run.id},
      actor: Backups.system()
    )
  end

  @doc """
  A finished run of `stamp` in backup directory `dir_id`, replacing any
  earlier one, and its real (small) files, with their sidecars, in the
  backup directory configured now (which another node's `dir_id` can stand
  for). Options: `:components` (default `[:db]`), `:parts` (how many files
  the media has, default 1) and `:artifacts` (a function that changes the
  recorded artifacts, and not the files).
  """
  @spec backup_set!(String.t() | nil, String.t(), keyword()) :: Backups.Run.t()
  def backup_set!(dir_id, stamp, opts \\ []) do
    Repo.delete_all(from(r in "backup_runs", where: r.stamp == ^stamp))
    components = Keyword.get(opts, :components, [:db])

    artifacts =
      for kind <- components,
          do: artifact!(kind, stamp, names(kind, stamp, Keyword.get(opts, :parts, 1)))

    %{
      stamp: stamp,
      trigger: "pre-empty-trash",
      chain_id: Ash.UUID.generate(),
      components: components,
      dir_id: dir_id
    }
    |> Backups.start_run!(actor: Backups.system())
    |> Backups.finish_run!(
      %{artifacts: Keyword.get(opts, :artifacts, & &1).(artifacts)},
      actor: Backups.system()
    )
  end

  defp names(:db, stamp, _parts), do: ["kiln-db-#{stamp}.dump"]
  defp names(:media, stamp, parts), do: Artifact.set_names(stamp, parts)

  defp artifact!(kind, stamp, names) do
    dir = Path.join(Backups.dir(), Artifact.subdir(kind))
    File.mkdir_p!(dir)

    parts =
      for name <- names do
        path = Path.join(dir, name)
        File.write!(path, "the content of #{name}")
        {:ok, sha256, bytes} = Checksum.file(path)
        %{"name" => name, "bytes" => bytes, "sha256" => sha256}
      end

    :ok =
      Checksum.write_sidecar(
        Path.join(dir, Artifact.sidecar_name(kind, stamp)),
        Enum.map(parts, &{&1["name"], &1["sha256"]})
      )

    bytes = parts |> Enum.map(& &1["bytes"]) |> Enum.sum()

    case parts do
      [one] ->
        %{kind: kind, name: one["name"], bytes: bytes, sha256: one["sha256"], verified: true}

      parts ->
        name = "kiln-#{kind}-#{stamp}"
        %{kind: kind, name: name, bytes: bytes, verified: true, parts: parts}
    end
  end

  @doc "The hold as it is stored now, its token included."
  @spec stored(OperationHold.t()) :: OperationHold.t() | nil
  def stored(%OperationHold{id: id}),
    do: Backups.get_backup_operation_hold!(id, actor: Backups.system())

  @doc """
  Put `hold` into `status` (text) out of band: a value a later release
  writes, which this one loads as `KilnCMS.Types.UnknownAtom`.
  """
  @spec force_status!(OperationHold.t(), String.t()) :: :ok
  def force_status!(%OperationHold{id: id}, status) do
    {1, _} =
      Repo.update_all(from(h in "backup_operation_holds", where: h.id == type(^id, :binary_id)),
        set: [status: status]
      )

    :ok
  end

  @doc "Move a hold's timestamps `seconds` into the past, out of band."
  @spec backdate!(OperationHold.t(), [atom()], integer()) :: :ok
  def backdate!(%OperationHold{id: id}, fields, seconds) do
    at = DateTime.add(DateTime.utc_now(), -seconds, :second)

    {1, _} =
      Repo.update_all(from(h in "backup_operation_holds", where: h.id == type(^id, :binary_id)),
        set: Enum.map(fields, &{&1, at})
      )

    :ok
  end

  @doc "Every hold, as the platform admin `admin` reads them."
  @spec all(term()) :: [OperationHold.t()]
  def all(admin), do: Backups.list_backup_operation_holds!(actor: admin)
end
