defmodule KilnCMS.Backups.Destination.Pass do
  @moduledoc """
  What one retention pass on a destination remembers between its calls
  (#3765, #3918).

  Every `KilnCMS.Backups.Destination.call/4` runs the adapter in a process
  of its own, so nothing an adapter learned in one call (how the server
  spells a folder, whether the store lists versions) reaches the next: a
  pass over N backups asked N times. A pass is a table the process running
  the pass owns, handed to Kiln's own adapters as the `:pass` option of
  their core-only functions. A plugin's adapter is never given one.

  It lives exactly as long as the pass: `close/1` removes it, and so does
  the death of the process that made it, so nothing remembered outlives a
  rename or a changed permission on the server by more than one pass. A
  call that finds its table gone reads nothing and writes nothing.

  Nothing read from it is trusted as it is. Each adapter checks what it
  reads against its own settings before it uses it (an SFTP base must be
  the stored path in another Unicode form, `KilnCMS.Backups.Destination.Sftp`),
  and what is remembered only ever saves a question: a call whose remembered
  answer turns out wrong asks again.
  """

  @typedoc "A pass: the table its process owns."
  @type t :: :ets.table()

  @doc "A new, empty pass, owned by the calling process."
  @spec new() :: t()
  def new, do: :ets.new(__MODULE__, [:set, :public, read_concurrency: false])

  @doc "Ends `pass`. One already gone, or `nil`, is fine."
  @spec close(t() | nil) :: :ok
  def close(nil), do: :ok

  def close(pass) do
    :ets.delete(pass)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "What `pass` remembers under `key`: `{:ok, value}` or `:none` (also for no pass)."
  @spec get(t() | nil, term()) :: {:ok, term()} | :none
  def get(nil, _key), do: :none

  def get(pass, key) do
    case :ets.lookup(pass, key) do
      [{^key, value}] -> {:ok, value}
      [] -> :none
    end
  rescue
    ArgumentError -> :none
  end

  @doc "Remembers `value` under `key`. Nothing happens without a pass."
  @spec put(t() | nil, term(), term()) :: :ok
  def put(nil, _key, _value), do: :ok

  def put(pass, key, value) do
    :ets.insert(pass, {key, value})
    :ok
  rescue
    ArgumentError -> :ok
  end

  @doc "Forgets `key`."
  @spec forget(t() | nil, term()) :: :ok
  def forget(nil, _key), do: :ok

  def forget(pass, key) do
    :ets.delete(pass, key)
    :ok
  rescue
    ArgumentError -> :ok
  end
end
