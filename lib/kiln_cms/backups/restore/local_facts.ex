defmodule KilnCMS.Backups.Restore.LocalFacts do
  @moduledoc """
  What the restore preflight sees on this host (part of #2226): whether a
  set's files changed while it ran, the free space in the backup directory,
  how this site stores media, and which tools are installed. It's designed
  not to change anything.

  ## File changes

  `files/2` runs before the first file is hashed and again after the last
  archive read, and `compare/2` compares the two. A difference in any file's
  type, device, inode, size, mtime or ctime counts as a change.

  This isn't atomic. Files are opened by name, so a file swapped in and back
  between the two looks might not be seen, and times are compared in whole
  seconds. The answer can also be out of date as soon as it's given.
  """

  alias KilnCMS.Backups.{Artifact, Preflight}
  alias KilnCMS.Backups.Restore.{Reader, Set}
  alias KilnCMS.Storage

  @df_limits [max_bytes: 65_536, max_lines: 100, timeout: 10_000]
  @fields [:type, :major_device, :minor_device, :inode, :size, :mtime, :ctime]

  @typedoc "What each path looked like: its fields, or why it couldn't be read."
  @type files :: %{optional(Path.t()) => {:ok, map()} | {:error, File.posix()}}

  @doc "How the data files and sidecars of `set`'s usable `kinds` look now."
  @spec files(Set.t(), [:db | :media]) :: files()
  def files(%Set{} = set, kinds) do
    for kind <- kinds,
        {:ok, component} <- [set.components[kind]],
        name <- [
          Artifact.sidecar_name(kind, set.stamp) | Enum.map(component.files, & &1.name)
        ],
        path = Path.join([set.dir, Artifact.subdir(kind), name]),
        into: %{},
        do: {path, look(path)}
  end

  # `lstat`, so a symlink is looked at rather than followed. The names passed
  # `Artifact.checked_files/2`.
  # sobelow_skip ["Traversal.FileModule"]
  defp look(path) do
    with {:ok, stat} <- File.lstat(path, time: :posix), do: {:ok, Map.take(stat, @fields)}
  end

  @doc """
  `:changed` when the two looks differ. `:unknown` when they match but a file
  couldn't be looked at, or there were none. A file missing both times is
  unchanged: that it's missing is the file check's to report.
  """
  @spec compare(files(), files()) :: :same | :changed | :unknown
  def compare(before, later) do
    cond do
      before != later -> :changed
      before == %{} -> :unknown
      Enum.any?(before, &unreadable?/1) -> :unknown
      true -> :same
    end
  end

  defp unreadable?({_path, {:error, reason}}), do: reason != :enoent
  defp unreadable?({_path, {:ok, _fields}}), do: false

  @doc """
  The free space where the backup directory is (or its nearest parent that
  exists). A fact, not a verdict: nothing here knows where a restore would
  write or how much it would need.

  Runs `df` through `KilnCMS.Backups.Restore.Reader`, with `limits`, its
  cleared environment and its other limits. A `df` that fails or is stopped
  is unknown. `dir` must be absolute.
  """
  @spec free_bytes(Path.t(), keyword()) :: {:ok, non_neg_integer()} | :unknown
  def free_bytes(dir, limits \\ @df_limits) do
    with df when is_binary(df) <- System.find_executable("df"),
         {:ok, output} <- Reader.read(Path.expand(df), ["-Pk", existing(dir)], limits),
         {:ok, bytes} <- Preflight.parse_df(output) do
      {:ok, bytes}
    else
      _no_reading -> :unknown
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp existing(path) do
    if File.dir?(path) or Path.dirname(path) == path,
      do: path,
      else: path |> Path.dirname() |> existing()
  end

  @doc """
  How this site stores media: `:local`, `:s3` or `:other`. For local storage,
  also whether `public/` and `private/` share a parent directory
  (`:one_root`, as `KILN_MEDIA_ROOT` sets up). Read from settings. No path is
  returned and no file is looked at.
  """
  @spec media() :: %{
          storage: :local | :s3 | :other,
          layout: :one_root | :separate | :not_local | :unknown
        }
  def media do
    case Storage.adapter() do
      Storage.Local -> %{storage: :local, layout: local_layout()}
      Storage.S3 -> %{storage: :s3, layout: :not_local}
      _other -> %{storage: :other, layout: :unknown}
    end
  end

  defp local_layout do
    public = Storage.Local.root()
    private = Storage.Local.private_root()

    if Path.dirname(public) == Path.dirname(private) and Path.basename(public) == "public" and
         Path.basename(private) == "private",
       do: :one_root,
       else: :separate
  end

  @doc "Whether the tools `restore.sh` needs besides `pg_restore` are on `PATH`."
  @spec host_tools() :: %{tar: boolean(), sha256: boolean()}
  def host_tools,
    do: %{tar: installed?("tar"), sha256: installed?("sha256sum") or installed?("shasum")}

  defp installed?(name), do: System.find_executable(name) != nil
end
