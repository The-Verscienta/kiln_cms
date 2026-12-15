defmodule KilnCMS.Backups.Restore.Set do
  @moduledoc """
  The backup a preflight checks (part of #2226): which files, what they
  should hash to, and where that expectation came from. It comes from one of
  two places, and never from a path someone typed:

    * `from_run/2`: a `KilnCMS.Backups.Run` the caller was allowed to read.
    * `from_files/2`: a stamp whose files are in this backup directory. A
      pre-migrate backup has no run until it is imported, and after a failed
      upgrade there may be no database to ask.

  ## Evidence

  Each component says what its files are checked against: the digests the
  run recorded (`:run`), or the checksum sidecar (`:sidecar`) when there is
  no run or it recorded none. A sidecar sits beside its files, so a match
  only shows that they haven't changed since it was written.
  `manifest.json` is never read. A run's `verified` flag is kept as history
  (`recorded_verified`), and is neither trusted nor required.

  ## Refusals

  A set is refused whole (`{:error, code}`) when nothing about it can be
  checked. Otherwise each component is usable or refused on its own, so
  media with a missing part never makes the dump uncheckable.

  When there is a run, the files never override it: a data file of the stamp
  that it doesn't list refuses that component (`:run_and_files_disagree`).

  A component is `encrypted` when its artifact is (`Artifact.encrypted?/1`:
  the row says so or a name carries `.age`, #3824), from a run or from the
  files alone. Encrypted and plaintext data files of one stamp and kind are
  two sets: from the files alone they are refused as `:ambiguous`; with a
  run, the file it doesn't record refuses the component as
  `:run_and_files_disagree`.

  Only names that `KilnCMS.Backups.Artifact.checked_files/2` accepts are ever
  joined to a path. Files are listed, `lstat`ed and, for a sidecar, read.
  Nothing is written.
  """

  alias KilnCMS.Backups.{Artifact, Checksum, Run, WorkState}

  @enforce_keys [:stamp, :dir, :source, :components]
  defstruct [:stamp, :dir, :source, :run, components: %{}]

  @typedoc "Why a whole set, or one component, can't be checked."
  @type refusal ::
          :unsafe_stamp
          | :in_progress
          | :no_artifacts
          | :not_found
          | :unsafe_name
          | :ambiguous
          | :parts_incomplete
          | :run_and_files_disagree
          | :set_aside
          | :unexpected_file
          | :not_regular
          | :sidecar_missing
          | :sidecar_malformed
          | :sidecar_mismatch
          | :file_unreadable
          | :directory_unreadable

  @type component :: %{
          artifact: Artifact.t(),
          files: [Artifact.checked_file()],
          evidence: :run | :sidecar,
          recorded_verified: boolean() | nil,
          encrypted: boolean()
        }

  @type t :: %__MODULE__{
          stamp: String.t(),
          dir: Path.t(),
          source: :run | :files,
          run: Run.t() | nil,
          components: %{optional(:db | :media) => {:ok, component()} | {:refused, refusal()}}
        }

  @doc """
  The set a run records. The caller has already read `run` as an actor
  allowed to.
  """
  @spec from_run(Run.t(), Path.t()) :: {:ok, t()} | {:error, refusal()}
  def from_run(%Run{} = run, dir) do
    cond do
      not WorkState.valid_stamp?(run.stamp) ->
        {:error, :unsafe_stamp}

      run.status == :running ->
        {:error, :in_progress}

      true ->
        recorded = Enum.group_by(run.artifacts || [], & &1.kind)

        components =
          for kind <- Artifact.kinds(),
              component = run_component(Map.get(recorded, kind, []), kind, run, dir),
              component != :none,
              into: %{},
              do: {kind, component}

        if components == %{},
          do: {:error, :no_artifacts},
          else:
            {:ok,
             %__MODULE__{
               stamp: run.stamp,
               dir: dir,
               source: :run,
               run: run,
               components: components
             }}
    end
  end

  @doc """
  The set of `stamp` in the backup directory `dir`, from its files alone.

  A caller that can read the run uses `from_run/2`.
  """
  @spec from_files(Path.t(), String.t()) :: {:ok, t()} | {:error, refusal()}
  def from_files(dir, stamp) do
    cond do
      not WorkState.valid_stamp?(stamp) ->
        {:error, :unsafe_stamp}

      work_dir?(dir, stamp) ->
        {:error, :in_progress}

      true ->
        components =
          for kind <- Artifact.kinds(),
              component = files_component(kind, dir, stamp),
              component != :none,
              into: %{},
              do: {kind, component}

        found(components, dir, stamp)
    end
  end

  # A subdirectory that can't be listed says nothing about the stamp, so a
  # refusal for that alone doesn't make this stamp one that is here.
  defp found(components, dir, stamp) do
    cond do
      components == %{} ->
        {:error, :not_found}

      Enum.all?(components, &match?({_kind, {:refused, :directory_unreadable}}, &1)) ->
        {:error, :directory_unreadable}

      true ->
        {:ok, %__MODULE__{stamp: stamp, dir: dir, source: :files, components: components}}
    end
  end

  @doc "The components the set has, usable or refused."
  @spec kinds(t()) :: [:db | :media]
  def kinds(%__MODULE__{components: components}),
    do: Enum.filter(Artifact.kinds(), &Map.has_key?(components, &1))

  @doc """
  The set's usable components among `kinds`, as the run
  `KilnCMS.Backups.Verify` checks. With no run of its own, it is an unsaved
  struct that claims no digest: every file is checked against the sidecar.
  """
  @spec to_run(t(), [:db | :media]) :: Run.t()
  def to_run(%__MODULE__{} = set, kinds) do
    artifacts = for kind <- kinds, {:ok, %{artifact: a}} <- [set.components[kind]], do: a
    run = set.run || %Run{stamp: set.stamp, status: :succeeded, origin: :imported}
    %{run | artifacts: artifacts}
  end

  ## From a run

  defp run_component(artifacts, kind, run, dir) do
    case {artifacts, data_files(dir, kind, run.stamp)} do
      {_artifacts, {:error, code}} -> {:refused, code}
      {[], {:ok, []}} -> :none
      {[], {:ok, _files}} -> {:refused, :run_and_files_disagree}
      {[artifact], {:ok, here}} -> recorded_component(artifact, run.stamp, here)
      {[_, _ | _], _here} -> {:refused, :ambiguous}
    end
  end

  defp recorded_component(artifact, stamp, here) do
    case Artifact.checked_files(artifact, stamp) do
      {:error, _detail} ->
        {:refused, :unsafe_name}

      {:ok, files} ->
        names = Enum.map(files, & &1.name)

        if here -- names == [],
          do:
            {:ok,
             %{
               artifact: artifact,
               files: files,
               evidence: if(Enum.all?(files, & &1.sha256), do: :run, else: :sidecar),
               recorded_verified: artifact.verified == true,
               encrypted: Artifact.encrypted?(artifact)
             }},
          else: {:refused, :run_and_files_disagree}
    end
  end

  # The finished data files of the stamp in the kind's directory. With a run
  # these are the only names that matter: its status says whether it finished.
  defp data_files(dir, kind, stamp) do
    with {:ok, names} <- names(dir, kind, stamp) do
      {:ok, Enum.filter(names, &match?({:ok, %{partial?: false}}, Artifact.parse_file(&1)))}
    end
  end

  ## From the files alone

  defp files_component(kind, dir, stamp) do
    case names(dir, kind, stamp) do
      {:ok, []} -> :none
      {:ok, names} -> classified(names, kind, dir, stamp)
      {:error, code} -> {:refused, code}
    end
  end

  defp classified(names, kind, dir, stamp) do
    with {:ok, data} <- classify(names, kind),
         :ok <- one_encryption(data),
         {:ok, ordered} <- ordered(data),
         artifact = artifact(kind, stamp, ordered),
         {:ok, files} <- checked(artifact, stamp),
         sub = Path.join(dir, Artifact.subdir(kind)),
         :ok <- all_regular(files, sub),
         :ok <- sidecar(sub, kind, stamp, files) do
      {:ok,
       %{
         artifact: artifact,
         files: files,
         evidence: :sidecar,
         recorded_verified: nil,
         encrypted: Artifact.encrypted?(artifact)
       }}
    else
      {:error, code} -> {:refused, code}
    end
  end

  # Every name of the stamp must be understood: one this release doesn't know
  # could be part of the set.
  defp classify(names, kind) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, data} ->
      case {Artifact.parse_file(name), Artifact.parse_sidecar_name(name)} do
        {{:ok, %{partial?: true}}, _} -> {:halt, {:error, :in_progress}}
        {_, {:ok, %{partial?: true}}} -> {:halt, {:error, :in_progress}}
        {{:ok, %{kind: ^kind, part: part}}, _} -> {:cont, {:ok, [{part, name} | data]}}
        {_, {:ok, %{kind: ^kind}}} -> {:cont, {:ok, data}}
        _other -> {:halt, {:error, unknown(name)}}
      end
    end)
  end

  defp unknown(name) do
    if match?({:ok, _}, Artifact.parse_refused_name(name)), do: :set_aside, else: :unexpected_file
  end

  # Encrypted (`.age`, #3824) and plaintext data files of one stamp and kind
  # are two sets, not one: neither is chosen.
  defp one_encryption(data) do
    encrypted = Enum.map(data, fn {_part, name} -> Artifact.encrypted?(%{name: name}) end)
    if length(Enum.uniq(encrypted)) > 1, do: {:error, :ambiguous}, else: :ok
  end

  # A single file has no part number; parts must be exactly 1..n.
  defp ordered([]), do: {:error, :parts_incomplete}
  defp ordered([{nil, name}]), do: {:ok, [name]}

  defp ordered(data) do
    {parts, names} = data |> Enum.sort() |> Enum.unzip()

    cond do
      nil in parts -> {:error, :ambiguous}
      parts == Enum.to_list(1..length(parts)) -> {:ok, names}
      true -> {:error, :parts_incomplete}
    end
  end

  defp artifact(kind, _stamp, [name]) when kind == :db,
    do: %Artifact{kind: kind, name: name, parts: [], destinations: %{}}

  defp artifact(kind, stamp, names) do
    if names in [Artifact.set_names(stamp, 1), Artifact.set_names(stamp, 1, true)],
      do: %Artifact{kind: kind, name: hd(names), parts: [], destinations: %{}},
      else: %Artifact{
        kind: kind,
        name: "kiln-#{kind}-#{stamp}",
        parts: Enum.map(names, &%{"name" => &1}),
        destinations: %{}
      }
  end

  defp checked(artifact, stamp) do
    with {:error, _detail} <- Artifact.checked_files(artifact, stamp), do: {:error, :unsafe_name}
  end

  defp all_regular(files, sub) do
    Enum.reduce_while(files, :ok, fn file, :ok ->
      case regular(Path.join(sub, file.name)) do
        :ok -> {:cont, :ok}
        # Gone since it was listed.
        {:error, :enoent} -> {:halt, {:error, :file_unreadable}}
        {:error, _code} = error -> {:halt, error}
      end
    end)
  end

  # The sidecar must name exactly these files: one it leaves out has nothing
  # to be checked against, and one it adds is missing.
  defp sidecar(sub, kind, stamp, files) do
    path = Path.join(sub, Artifact.sidecar_name(kind, stamp))

    with :ok <- sidecar_regular(path),
         {:ok, entries} <- parse_sidecar(path),
         do: same_names(entries, files)
  end

  defp same_names(entries, files) do
    if Enum.map(entries, fn {_hex, name} -> name end) == Enum.map(files, & &1.name),
      do: :ok,
      else: {:error, :sidecar_mismatch}
  end

  defp sidecar_regular(path) do
    with {:error, :enoent} <- regular(path), do: {:error, :sidecar_missing}
  end

  defp parse_sidecar(path) do
    case Checksum.parse_sidecar(path) do
      {:ok, entries} -> {:ok, entries}
      {:error, :malformed} -> {:error, :sidecar_malformed}
      {:error, _reason} -> {:error, :file_unreadable}
    end
  end

  ## Files

  # Every name of `stamp` in the kind's directory. No directory holds nothing.
  # sobelow_skip ["Traversal.FileModule"]
  defp names(dir, kind, stamp) do
    case File.ls(Path.join(dir, Artifact.subdir(kind))) do
      {:ok, names} ->
        {:ok, names |> Enum.filter(&(Artifact.name_stamp(&1) == {:ok, stamp})) |> Enum.sort()}

      {:error, :enoent} ->
        {:ok, []}

      {:error, _reason} ->
        {:error, :directory_unreadable}
    end
  end

  # sobelow_skip ["Traversal.FileModule"]
  defp regular(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular}} -> :ok
      {:ok, _other} -> {:error, :not_regular}
      {:error, :enoent} -> {:error, :enoent}
      {:error, _reason} -> {:error, :file_unreadable}
    end
  end

  # `stamp` passed `valid_stamp?/1`, so it can't leave `.work`. Anything but
  # "not there" counts as still there.
  # sobelow_skip ["Traversal.FileModule"]
  defp work_dir?(dir, stamp),
    do: not match?({:error, :enoent}, File.lstat(WorkState.path(dir, stamp)))
end
