defmodule KilnCMS.Test.OperationHoldFiles do
  @moduledoc """
  What the `.keep` tests (#2228) share: a time limit that a stuck file call
  can't outlast, a marker of every kind that can be found in a backup
  directory, and the hard link paused or refused.

  The link seam is `config :kiln_cms, KilnCMS.Backups.Before, keep_link:`,
  so every caller is `async: false` and puts the config back.
  """
  import ExUnit.Assertions

  alias KilnCMS.Backups.Before
  alias KilnCMS.Backups.Before.Keep

  @doc """
  `fun`'s result, or a failure after `ms`. Not a task: a process stuck in a
  file call can't be killed until the call returns, and shutting one down
  would wait for it.
  """
  @spec within((-> result), pos_integer()) :: result when result: term()
  def within(fun, ms \\ 5_000) do
    test = self()
    ref = make_ref()
    callers = [test | Process.get(:"$callers", [])]

    {pid, monitor} =
      spawn_monitor(fn ->
        Process.put(:"$callers", callers)
        send(test, {ref, fun.()})
      end)

    receive do
      {^ref, result} ->
        Process.demonitor(monitor, [:flush])
        result

      {:DOWN, ^monitor, :process, ^pid, reason} ->
        flunk("it crashed: #{inspect(reason)}")
    after
      ms ->
        # Stops one that loops. One stuck in a file call stays until that
        # returns, and isn't waited for.
        Process.demonitor(monitor, [:flush])
        Process.exit(pid, :kill)
        flunk("still running after #{ms} ms")
    end
  end

  @doc "A FIFO at `path`. `unblock/1` frees anything stuck opening it."
  @spec fifo!(Path.t()) :: :ok
  def fifo!(path) do
    {_, 0} = System.cmd("mkfifo", [path])
    ExUnit.Callbacks.on_exit(fn -> unblock(path) end)
    :ok
  end

  @doc "Open and close `path` for reading and writing, which never waits."
  @spec unblock(Path.t()) :: :ok
  def unblock(path) do
    if match?({:ok, %File.Stat{type: :other}}, File.lstat(path)),
      do: System.cmd("sh", ["-c", "exec 3<>\"$1\"; sleep 0.1", "sh", path])

    :ok
  end

  @doc """
  Every kind of marker, as `{name, put!, owner}`: `put!` makes it at the
  path it is given, and `owner` is what `Keep.owner/1` says of it.
  """
  @spec markers() :: [{String.t(), (Path.t() -> term()), Keep.owner()}]
  def markers do
    [
      {"a hold's", &plant!(&1, Keep.token(:hold)), {:kiln, :hold}},
      {"a migrate run's", &plant!(&1, Keep.token(:pre_migrate)), {:kiln, :pre_migrate}},
      {"an old bare token", &File.write!(&1, String.duplicate("0a", 16)), {:kiln, :pre_migrate}},
      {"an unknown Kiln type", &plant!(&1, "kiln-keep:v1:later:" <> String.duplicate("a", 32)),
       {:kiln, :unknown}},
      {"an unknown Kiln version", &plant!(&1, "kiln-keep:v2:hold:x"), {:kiln, :unknown}},
      {"an oversized unknown Kiln marker",
       &File.write!(&1, "kiln-keep:v9:" <> String.duplicate("a", 100_000)), {:kiln, :unknown}},
      {"an unreadable one", &unreadable!/1, {:unreadable, :eacces}},
      {"an operator's empty one", &File.touch!/1, :operator},
      {"an operator's text", &File.write!(&1, "keep this, please"), :operator},
      {"an oversized one", &File.write!(&1, String.duplicate("x", 3_000_000)), :operator},
      {"a touched hold's",
       fn keep ->
         plant!(keep, Keep.token(:hold))
         File.touch!(keep)
       end, :operator},
      {"a FIFO", &fifo!/1, :operator},
      {"a symlink to a hold's", &symlink!/1, :operator},
      {"a dangling symlink", &File.ln_s!("nowhere", &1), :operator},
      {"a directory", &File.mkdir!/1, :operator}
    ]
  end

  @doc """
  Every way a backup file that should be at a path isn't it, as
  `{name, break!}`: `break!` is given the path of the whole file.
  """
  @spec breaks() :: [{String.t(), (Path.t() -> term())}]
  def breaks do
    [
      {"missing", &File.rm!/1},
      {"truncated", &truncate!/1},
      {"empty", &File.write!(&1, "")},
      {"a directory",
       fn path ->
         File.rm!(path)
         File.mkdir!(path)
       end},
      {"a symlink to the whole file",
       fn path ->
         File.rename!(path, path <> ".moved")
         File.ln_s!(path <> ".moved", path)
       end},
      {"a FIFO",
       fn path ->
         File.rm!(path)
         fifo!(path)
       end}
    ]
  end

  # Two bytes: losing only its final newline doesn't hurt a sidecar.
  defp truncate!(path) do
    content = File.read!(path)
    File.write!(path, binary_part(content, 0, byte_size(content) - 2))
  end

  @doc """
  What `path` is now, to compare with later: everything but when it was last
  read, which reading it changes.
  """
  @spec snapshot!(Path.t()) :: File.Stat.t()
  def snapshot!(path), do: %{File.lstat!(path, time: :posix) | atime: nil}

  @doc "A marker holding `token` at `keep`, with the mtime Kiln gives one."
  @spec plant!(Path.t(), String.t()) :: :ok
  def plant!(keep, token) do
    File.write!(keep, token)
    File.touch!(keep, Keep.mtime())
  end

  defp unreadable!(keep) do
    plant!(keep, Keep.token(:hold))
    # Not `File.chmod!/2`, which sets the mtime to now.
    {_, 0} = System.cmd("chmod", ["0000", keep])
  end

  defp symlink!(keep) do
    target = keep <> ".target"
    plant!(target, Keep.token(:hold))
    File.ln_s!(target, keep)
  end

  @doc "Run `link` in place of the hard link from now on."
  @spec put_link!((Path.t(), Path.t() -> :ok | {:error, term()})) :: :ok
  def put_link!(link), do: put_before!(:keep_link, link)

  @doc "Set one `KilnCMS.Backups.Before` key, leaving the others."
  @spec put_before!(atom(), term()) :: :ok
  def put_before!(key, value) do
    env = Application.get_env(:kiln_cms, Before, [])
    Application.put_env(:kiln_cms, Before, Keyword.put(env, key, value))
  end

  @doc """
  Pause every hard link: `{:linking, pid, keep}` and `{:linked, pid, keep}`
  come to the calling process before and after it, and each waits for
  `send(pid, :go)`.
  """
  @spec pause_links!() :: :ok
  def pause_links! do
    test = self()

    put_link!(fn tmp, keep ->
      pause(test, :linking, keep)
      result = File.ln(tmp, keep)
      pause(test, :linked, keep)
      result
    end)
  end

  defp pause(test, what, keep) do
    send(test, {what, self(), keep})

    receive do
      :go -> :ok
    after
      10_000 -> :ok
    end
  end
end
