defmodule KilnCMS.Backups.Before.SetFiles do
  @moduledoc """
  Whether a backup set's files are in this node's backup directory, as its
  run recorded them (#2228). A `.keep` keeps a set from being deleted, but
  says nothing of whether it is there, so a hold's claim also asks this
  (`KilnCMS.Backups.Before.Holds`).

  Every component asked for must have a verified artifact in the run. Each
  file the run records for the component must be a regular file of its
  recorded size: every part of a media set, with no file retention
  recorded as pruned. The component's checksum sidecar must be a regular
  file long enough for its lines, since its own size isn't recorded. Which
  names may be joined to a path is `KilnCMS.Backups.Artifact.checked_files/2`'s.

  Files are only looked at (`lstat`), never opened or hashed, so this takes
  no longer for a large set, never waits on a FIFO and follows no symlink.
  Content changed without changing its size isn't noticed: that is
  `KilnCMS.Backups.Verify`'s.
  """

  alias KilnCMS.Backups.{Artifact, Run}

  @doc """
  `:ok` when every file of `run`'s `components` is in `dir`, whole.
  `{:error, :set_missing}` when one isn't (missing, not regular, another
  size, or not recorded well enough to tell, a component this release
  doesn't know included), `{:error, :set_unreadable}` when one can't be
  looked at.
  """
  @spec check(Path.t(), Run.t(), [term()]) :: :ok | {:error, :set_missing | :set_unreadable}
  def check(dir, %Run{} = run, components),
    do: each(components, &component(dir, run, &1))

  # `artifact.kind` is one of `Artifact.kinds/0`, so an unknown component
  # has none.
  defp component(dir, run, component) do
    artifacts = Enum.filter(run.artifacts || [], &(&1.kind == component))

    if Enum.any?(artifacts, &(&1.verified == true)),
      do: each(artifacts, &artifact(dir, run.stamp, &1)),
      else: {:error, :set_missing}
  end

  defp artifact(dir, stamp, artifact) do
    sub = Path.join(dir, Artifact.subdir(artifact.kind))

    case Artifact.checked_files(artifact, stamp) do
      {:ok, files} ->
        with :ok <- each(files, &file(sub, &1, artifact)),
             do: sidecar(sub, stamp, artifact, files)

      {:error, _unsafe_name} ->
        {:error, :set_missing}
    end
  end

  defp file(sub, %{bytes: bytes} = file, artifact) do
    # A size that isn't recorded (nil) is no file's.
    if Artifact.pruned_here?(file, artifact),
      do: {:error, :set_missing},
      else: regular(Path.join(sub, file.name), &(&1 === bytes))
  end

  # A line per file: a digest's 64 digits, two separators, the name and a
  # newline (`sha256sum`'s own format). Only the last newline can go.
  defp sidecar(sub, stamp, artifact, files) do
    whole = files |> Enum.map(&(64 + 2 + byte_size(&1.name) + 1)) |> Enum.sum()

    regular(Path.join(sub, Artifact.sidecar_name(artifact.kind, stamp)), &(&1 >= whole - 1))
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp regular(path, size?) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} ->
        if size?.(size), do: :ok, else: {:error, :set_missing}

      {:ok, %File.Stat{}} ->
        {:error, :set_missing}

      {:error, :enoent} ->
        {:error, :set_missing}

      {:error, _posix} ->
        {:error, :set_unreadable}
    end
  end

  # `:ok` for every one, or the first that isn't.
  defp each(items, check) do
    Enum.reduce_while(items, :ok, fn item, :ok ->
      case check.(item) do
        :ok -> {:cont, :ok}
        {:error, _} = error -> {:halt, error}
      end
    end)
  end
end
