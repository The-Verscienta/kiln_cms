defmodule KilnCMS.Backups.Before.Keep do
  @moduledoc """
  The `db/kiln-<stamp>.keep` a backup taken before a risky operation is
  pinned by (#2228): the pre-migrate backup's
  (`KilnCMS.Backups.Before.Migrate`, ADR 0098) and an operation hold's
  (`KilnCMS.Backups.OperationHold`, ADR 0099).

  A `.keep` is a recovery point to retention and to `backup.sh prune`, which
  only test that it exists: nothing reads its content or its mtime. So both
  are ours to use.

  ## One owner

  A Kiln-made `.keep` has one owner for its whole life, the hold or the
  migrate run whose token it holds, and is never handed over:
  `kiln-keep:v1:<type>:<32 hex digits>`, where the type is `hold` or
  `pre-migrate` (`token/1`). `owner/1` reads what is there:

    * Any other content starting `kiln-keep:` is Kiln's too (a later
      release's), never an operator's.
    * 32 bare hex digits are a pre-migrate marker from before tokens named
      their owner.
    * Anything else is an operator's: an empty file, other text, an entry
      that isn't a regular file (Kiln never makes one), or a marker holding
      a whole token whose mtime isn't the one it was made with (see
      "Released only while untouched").

  Reading never blocks and is bounded: `lstat` first, since opening a FIFO
  waits for a writer, then at most 256 bytes of a regular file.

  ## Created whole

  `publish/3` writes a temporary file in the same directory, syncs it, makes
  it 0600, sets its mtime to a fixed past time and hard-links it into place
  (as `KilnCMS.Backups.DirId` does), so a reader sees no marker or the whole
  one, and only one caller can create it. An error from the link can come
  after the link was made (a network filesystem's retried call), so the
  marker is looked at before the answer is decided. The temporary file
  (`.kiln-keep.*.tmp`, which no reader of `db/` looks at) is always removed,
  unless the node dies first.

  A filesystem without hard links gets no marker from `publish/3`. Only a
  migrate run may fall back to `create/2`, an exclusive create, which can be
  seen (or left by a crash) empty: for its own fresh dump, and for a set it
  reuses, each with the token of the publish that failed. A hold never does.

  ## Released only while untouched

  `remove/3` deletes a marker only while it is a regular file holding
  exactly the token **and** still has the mtime it was made with: an
  operator who ran `touch` on it has adopted it, and it stays. The inode and
  device play no part (a remount can change the device). The check and the
  delete are two calls, so a marker replaced or touched between them is
  still deleted; that window is microseconds, and no portable call closes
  it.

  `ours?/3` and `release/1` are the pre-migrate side, which finds its marker
  again from the status file. A bare token recorded before the mtime was is
  still judged by its inode, device and content, as it always was, so
  nothing is deleted that wasn't before.

  Disk only: nothing here touches Ash or Oban, so the pre-migrate path can
  call it (`test/kiln_cms/backups/before_migrate_boundary_test.exs`).
  """

  alias KilnCMS.Backups.Artifact

  require Record

  Record.defrecordp(
    :file_info,
    Record.extract(:file_info, from_lib: "kernel/include/file.hrl")
  )

  # 2000-01-01T00:00:00Z: no operator's `touch` gives it by accident.
  @mtime 946_684_800

  # Above any token, so a whole marker is always read whole.
  @read_bytes 256

  @prefix "kiln-keep:"
  @token ~r/\Akiln-keep:v1:(hold|pre-migrate):[0-9a-f]{32}\z/
  @bare_token ~r/\A[0-9a-f]{32}\z/

  @types %{hold: "hold", pre_migrate: "pre-migrate"}

  @typedoc "Who made a `.keep` that is there, `:none` when nothing is."
  @type owner ::
          :none | :operator | {:kiln, :hold | :pre_migrate | :unknown} | {:unreadable, term()}

  @typedoc "`[inode, major_device, minor_device, token]`, as the status file records it."
  @type identity :: [non_neg_integer() | String.t()]

  @doc "The `.keep` that pins `stamp` in backup directory `dir`: `db/kiln-<stamp>.keep`."
  @spec path(Path.t(), String.t()) :: Path.t()
  def path(dir, stamp), do: Path.join([dir, "db", Artifact.keep_name(stamp)])

  @doc "A new token for a marker of `type`."
  @spec token(:hold | :pre_migrate) :: String.t()
  def token(type), do: "#{@prefix}v1:#{Map.fetch!(@types, type)}:#{hex()}"

  @doc "The mtime a marker is made with (Unix seconds)."
  @spec mtime() :: integer()
  def mtime, do: @mtime

  ## Reading

  @doc """
  At most `limit` bytes of `path`, when it is a regular file:
  `{:ok, content, stat}` (the stat's times in Unix seconds). `:missing`,
  `:not_regular` (never opened) or `{:error, posix}` otherwise.
  """
  @spec read(Path.t(), pos_integer()) ::
          {:ok, binary(), File.Stat.t()} | :missing | :not_regular | {:error, term()}
  # sobelow_skip ["Traversal.FileModule"]
  def read(path, limit) do
    with {:ok, %File.Stat{type: :regular} = stat} <- File.lstat(path, time: :posix),
         {:ok, content} <- read_start(path, limit) do
      {:ok, content, stat}
    else
      {:ok, %File.Stat{}} -> :not_regular
      {:error, :enoent} -> :missing
      {:error, posix} -> {:error, posix}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp read_start(path, limit) do
    with {:ok, io} <- File.open(path, [:read, :raw, :binary]) do
      try do
        case :file.read(io, limit) do
          :eof -> {:ok, ""}
          result -> result
        end
      after
        File.close(io)
      end
    end
  end

  @doc "Who made `keep` (see the moduledoc)."
  @spec owner(Path.t()) :: owner()
  def owner(keep) do
    case read(keep, @read_bytes) do
      {:ok, content, stat} -> content_owner(content, stat)
      :missing -> :none
      :not_regular -> :operator
      {:error, posix} -> {:unreadable, posix}
    end
  end

  # A bare token says nothing by its mtime: it was made with the time of day.
  defp content_owner(content, stat) do
    cond do
      Regex.match?(@bare_token, content) -> {:kiln, :pre_migrate}
      type = type(content) -> if(stat.mtime == @mtime, do: {:kiln, type}, else: :operator)
      String.starts_with?(content, @prefix) -> {:kiln, :unknown}
      true -> :operator
    end
  end

  defp type(content) do
    case Regex.run(@token, content) do
      [_, "hold"] -> :hold
      [_, "pre-migrate"] -> :pre_migrate
      nil -> if Regex.match?(@bare_token, content), do: :pre_migrate
    end
  end

  @doc "Whether `keep` is an empty regular file."
  @spec empty?(Path.t()) :: boolean()
  def empty?(keep), do: match?({:ok, "", _stat}, read(keep, @read_bytes))

  @doc """
  Whether `keep` is a regular file holding exactly `token`: `{:ours, stat}`,
  `:missing`, `:other` or `{:error, posix}`. Its mtime isn't judged: a marker
  an operator touched still pins the set.
  """
  @spec match(Path.t(), String.t()) ::
          {:ours, File.Stat.t()} | :missing | :other | {:error, term()}
  def match(keep, token) when is_binary(token), do: look().(keep, token)

  defp do_match(keep, token) do
    case read(keep, @read_bytes) do
      {:ok, ^token, stat} -> {:ours, stat}
      {:ok, _other, _stat} -> :other
      :not_regular -> :other
      missing_or_error -> missing_or_error
    end
  end

  ## Creating

  @doc """
  Put a whole marker holding `token` at `keep` (see "Created whole"):

    * `{:ok, :created}`: this call made it.
    * `{:ok, :existing}`: one holding this token is already there (a
      concurrent call with the same token).
    * `{:error, :taken}`: something else is there.
    * `{:error, {:link, posix}}`: the hard link failed, which is what a
      filesystem without them answers.
    * `{:error, posix}`: the temporary file couldn't be written.

  With `lenient?: true` (a migrate run) a sync or an mtime the filesystem
  refuses doesn't fail it.
  """
  @spec publish(Path.t(), String.t(), keyword()) ::
          {:ok, :created | :existing} | {:error, :taken | {:link, term()} | term()}
  # sobelow_skip ["Traversal.FileModule"]
  def publish(keep, token, opts \\ []) do
    tmp = temp(keep)

    try do
      with :ok <- write(tmp, token, Keyword.get(opts, :lenient?, false)),
           {:ours, stat} <- match(tmp, token) do
        tmp |> link().(keep) |> linked(keep, token, stat)
      else
        {:error, posix} -> {:error, posix}
        _replaced -> {:error, :eio}
      end
    after
      File.rm(tmp)
    end
  end

  defp linked(:ok, _keep, _token, _stat), do: {:ok, :created}

  defp linked({:error, reason}, keep, token, tmp) do
    case {match(keep, token), reason} do
      {{:ours, stat}, _reason} ->
        {:ok, if(file_id(stat) == file_id(tmp), do: :created, else: :existing)}

      {_not_ours, :eexist} ->
        {:error, :taken}

      {_not_ours, posix} ->
        {:error, {:link, posix}}
    end
  end

  @doc """
  Create a marker holding `token` at `keep` exclusively: `:ok`,
  `{:error, :taken}` or `{:error, posix}`. It can be seen empty while it is
  written, so it is only for a migrate run whose `publish/3` failed (see
  "Created whole"). A failed write removes the file this call created.
  """
  @spec create(Path.t(), String.t()) :: :ok | {:error, :taken | term()}
  def create(keep, token) do
    case write(keep, token, true) do
      :ok -> :ok
      {:error, :eexist} -> if(ours_there?(keep, token), do: :ok, else: {:error, :taken})
      {:error, posix} -> {:error, posix}
    end
  end

  # A link that was reported failed, and couldn't be looked at then.
  defp ours_there?(keep, token), do: match?({:ours, _stat}, match(keep, token))

  # An exclusive create. `lenient?`: the content and the mode must land; a
  # sync or an mtime the filesystem refuses needn't.
  # sobelow_skip ["Traversal.FileModule"]
  defp write(path, token, lenient?) do
    with {:ok, io} <- File.open(path, [:write, :exclusive, :binary]) do
      created = File.lstat(path, time: :posix)

      written =
        try do
          with :ok <- IO.binwrite(io, token), do: lenient(:file.sync(io), lenient?)
        after
          File.close(io)
        end

      with :ok <- written,
           :ok <- File.chmod(path, 0o600),
           :ok <- lenient(set_mtime(path), lenient?) do
        :ok
      else
        {:error, posix} ->
          undo(path, created)
          {:error, posix}
      end
    end
  end

  # Not `File.touch/2`, which creates a file that is gone. Read back when it
  # matters: a filesystem may take the call and keep another time, and a
  # hold's marker with the wrong one could never be released.
  # sobelow_skip ["Traversal.FileModule"]
  defp set_mtime(path) do
    info = file_info(mtime: @mtime)

    with :ok <- :file.write_file_info(path, info, [:raw, time: :posix]),
         {:ok, %File.Stat{mtime: @mtime}} <- File.lstat(path, time: :posix) do
      :ok
    else
      {:ok, %File.Stat{}} -> {:error, :enotsup}
      {:error, posix} -> {:error, posix}
    end
  end

  defp lenient({:error, _posix}, true), do: :ok
  defp lenient(result, _lenient?), do: result

  # Only the file this call created, not one that replaced it.
  # sobelow_skip ["Traversal.FileModule"]
  defp undo(path, {:ok, created}) do
    case File.lstat(path, time: :posix) do
      {:ok, stat} -> if file_id(stat) == file_id(created), do: File.rm(path)
      {:error, _} -> :ok
    end
  end

  defp undo(_path, _unknown), do: :ok

  @doc """
  Whether the directory of `keep` has hard links, tried with two temporary
  names: `true`, `false`, or `:unknown` when not even a file can be written
  there.
  """
  @spec links?(Path.t()) :: boolean() | :unknown
  # sobelow_skip ["Traversal.FileModule"]
  def links?(keep) do
    {one, two} = {temp(keep), temp(keep)}

    try do
      case write(one, "", true) do
        :ok -> link().(one, two) == :ok
        {:error, _posix} -> :unknown
      end
    after
      File.rm(one)
      File.rm(two)
    end
  end

  ## Removing

  @doc """
  Delete `keep` only while it holds exactly `token` and has the mtime it was
  made with (see "Released only while untouched"): `:released`, `:gone`
  (nothing there), `:kept` (not that file, or touched), or
  `{:error, posix}` (it couldn't be read or deleted, so it may still be
  ours).
  """
  @spec remove(Path.t(), String.t(), integer()) :: :released | :gone | :kept | {:error, term()}
  # sobelow_skip ["Traversal.FileModule"]
  def remove(keep, token, mtime \\ @mtime) do
    with {:ours, %File.Stat{mtime: ^mtime}} <- match(keep, token),
         :ok <- File.rm(keep) do
      :released
    else
      {:ours, _touched} -> :kept
      :other -> :kept
      :missing -> :gone
      {:error, :enoent} -> :gone
      {:error, posix} -> {:error, posix}
    end
  end

  ## The pre-migrate status file's record

  @doc """
  What a migrate run records of the marker it just made at `keep`:
  `{:ok, %{identity: identity, mtime: mtime}}`, or `{:error, posix}`. The
  mtime is the file's own, so a filesystem that refused the fixed one is
  still matched by what the marker has.
  """
  @spec identify(Path.t(), String.t()) ::
          {:ok, %{identity: identity(), mtime: integer()}} | {:error, term()}
  def identify(keep, token) do
    case match(keep, token) do
      {:ours, stat} -> {:ok, %{identity: file_id(stat) ++ [token], mtime: stat.mtime}}
      {:error, posix} -> {:error, posix}
      _replaced -> {:error, :enoent}
    end
  end

  @doc """
  Whether `keep` is still the pre-migrate marker recorded as `identity` and
  `mtime` (nil when none was recorded). A named token must match exactly,
  with the recorded mtime (the fixed one when none was). A bare token, from
  before that, must match by inode, device and content. A token of any other
  kind (a hold's) is never ours.
  """
  @spec ours?(Path.t(), term(), integer() | nil) :: boolean()
  def ours?(keep, [inode, major, minor, token], mtime) when is_binary(token) do
    with :pre_migrate <- type(token), {:ours, stat} <- match(keep, token) do
      if Regex.match?(@bare_token, token),
        do: file_id(stat) == [inode, major, minor],
        else: stat.mtime == (mtime || @mtime)
    else
      _not_ours -> false
    end
  end

  def ours?(_keep, _identity, _mtime), do: false

  @doc """
  Delete the marker a migrate run recorded, only while it is still ours
  (`ours?/3`): `:released`, `:gone` (nothing there) or `:kept` (not ours, or
  the delete failed). One that was never ours is always `:kept`.
  """
  @spec release(map()) :: :released | :gone | :kept
  # sobelow_skip ["Traversal.FileModule"]
  def release(%{pinned_by_us: true, keep: keep, identity: identity, mtime: mtime}) do
    case File.lstat(keep) do
      {:error, :enoent} ->
        :gone

      _present ->
        if ours?(keep, identity, mtime) and File.rm(keep) == :ok, do: :released, else: :kept
    end
  end

  def release(_pin), do: :kept

  ## Helpers

  defp temp(keep), do: Path.join(Path.dirname(keep), ".kiln-keep.#{hex()}.tmp")

  defp hex, do: Base.encode16(:crypto.strong_rand_bytes(16), case: :lower)

  defp file_id(%File.Stat{inode: inode, major_device: major, minor_device: minor}),
    do: [inode, major, minor]

  # `config :kiln_cms, KilnCMS.Backups.Before, keep_link:` (tests only): the
  # hard link, so a test can pause around it or be a filesystem without it.
  # sobelow_skip ["Traversal.FileModule"]
  defp link, do: seam(:keep_link, &File.ln/2)

  # `keep_look:` (tests only): `match/2`, so a test can be a filesystem that
  # doesn't show a file at once, or fails to.
  defp look, do: seam(:keep_look, &do_match/2)

  defp seam(key, default) do
    :kiln_cms
    |> Application.get_env(KilnCMS.Backups.Before, [])
    |> Keyword.get(key, default)
  end
end
