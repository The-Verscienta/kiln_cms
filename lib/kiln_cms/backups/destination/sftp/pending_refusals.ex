defmodule KilnCMS.Backups.Destination.Sftp.PendingRefusals do
  @moduledoc """
  The host key refusals this node met and hasn't stamped on their
  destination yet (#3767), in a node-local ETS table that outlives the
  adapter process that met them.

  `KilnCMS.Backups.Destination.Sftp.HostKeyAlert.refused/2` keeps a refusal
  here before its first database call and drops it once the row says so, so
  one whose write failed, or whose process was killed in the middle of it,
  is still known. Retention stamps what is left before it prunes anything
  (`HostKeyAlert.flush_refusals/0`).

  An entry is the destination's id, the fingerprint the refused contact
  expected, and when it was refused. Only the latest per id and fingerprint
  is kept. The id must be a UUID: no other can name a row, so its entry
  could never be stamped and would stop retention for good.

  **Node-local, and gone with the node.** Another node doesn't see an entry,
  and a restart loses it. It can't be kept in Postgres: Postgres is what
  just refused the write.

  This process only owns the table. Started before Oban in
  `KilnCMS.Application`. Every function here treats a missing table as empty
  and never raises.
  """
  use GenServer

  @table :kiln_backup_sftp_pending_refusals

  @type refusal :: {id :: String.t(), fingerprint :: String.t(), at :: DateTime.t()}

  @doc false
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @doc "Keep a refusal until it is stamped. One whose id is no UUID is not kept."
  @spec keep(String.t(), String.t(), DateTime.t()) :: :ok
  def keep(id, fingerprint, %DateTime{} = at) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        us = DateTime.to_unix(at, :microsecond)
        # The new one first: whatever runs beside this, the latest is there.
        :ets.insert(@table, {{id, fingerprint, us}})
        delete_older(id, fingerprint, us, :<)

      :error ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc """
  Forget the refusals of `fingerprint` on `id` up to `at`: stamped, or
  nothing left to stamp. One met since stays.
  """
  @spec drop(String.t(), String.t(), DateTime.t()) :: :ok
  def drop(id, fingerprint, %DateTime{} = at) do
    case Ecto.UUID.cast(id) do
      {:ok, id} ->
        delete_older(id, fingerprint, DateTime.to_unix(at, :microsecond), :"=<")

      :error ->
        :ok
    end
  rescue
    ArgumentError -> :ok
  end

  @doc "What is kept, oldest first."
  @spec all() :: [refusal()]
  def all do
    @table
    |> :ets.tab2list()
    |> Enum.sort_by(fn {{_id, _fingerprint, us}} -> us end)
    |> Enum.map(fn {{id, fingerprint, us}} ->
      {id, fingerprint, DateTime.from_unix!(us, :microsecond)}
    end)
  rescue
    ArgumentError -> []
  end

  @doc false
  # For tests: the table is the VM's.
  @spec clear() :: :ok
  def clear do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp delete_older(id, fingerprint, us, op) do
    :ets.select_delete(@table, [{{{id, fingerprint, :"$1"}}, [{op, :"$1", us}], [true]}])
    :ok
  end

  @impl GenServer
  def init(:ok) do
    :ets.new(@table, [:set, :public, :named_table])
    {:ok, nil}
  end
end
