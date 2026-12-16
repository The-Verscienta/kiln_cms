defmodule KilnCMS.Backups.Restore.Archive do
  @moduledoc """
  What the restore preflight reads from a database dump (part of #2226),
  without a database: `pg_restore` lists the archive, and prints one table,
  `schema_migrations`.

  No archive text leaves this module. It returns whole numbers, extension
  names made only of letters, digits, `_` and `-`, or a fixed code. It never
  passes `--dbname` and never runs what `pg_restore` prints.

  ## Reading the migrations

  The output must be exactly what `pg_restore` writes for that table: one
  `COPY public.schema_migrations (version, inserted_at)` block with its end
  marker, valid rows without repeats, and around it only blank lines,
  comments, `SET` lines, the fixed `search_path` line and
  `\\restrict`/`\\unrestrict`. The command must also exit 0. Anything else is
  unknown: an error after the rows, or text among them, could mean rows are
  missing. A match doesn't prove the file is safe to restore.

  ## Which `pg_restore`

  Only version 12 and later is asked to read. Before 12, `--file=-` isn't
  known to mean standard output: if it named a file called `-`, reading would
  create one.

  ## An encrypted dump

  Its plaintext is passed on standard input (`{:stdin, input}`, from
  `KilnCMS.Backups.Restore.Decrypt.plaintext/3`), never written to disk:
  `pg_restore` reads an archive from standard input when it is given no file
  (`KilnCMS.Backups.Restore.Reader.read_stdin/4`).
  """

  alias KilnCMS.Backups.ArchiveHeader
  alias KilnCMS.Backups.Restore.Reader

  @min_major 12
  @version_limits [max_bytes: 4_096, max_lines: 16, timeout: 10_000]

  # 2^63 - 1, the largest a `bigint` column holds.
  @max_version 9_223_372_036_854_775_807

  @copy "COPY public.schema_migrations (version, inserted_at) FROM stdin;"
  @row ~r/\A(\d{1,19})\t(?:\\N|\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}(?:\.\d{1,6})?)\z/
  @search_path "SELECT pg_catalog.set_config('search_path', '', false);"

  @typedoc "A `pg_restore` that may be asked to read."
  @type tool :: %{exe: Path.t(), major: pos_integer()}

  @typedoc "A dump on disk, or a decrypted one's plaintext for standard input."
  @type source :: Path.t() | {:stdin, Reader.input()}

  @type contents :: %{
          source_major: pos_integer() | :unknown,
          format: :custom | :other | :unknown,
          extensions: {:ok, [String.t()]} | :unknown
        }

  @doc """
  Find `name` (a program name or path) and check that it is a `pg_restore`
  that can read an archive to standard output.
  """
  @spec tool(String.t()) ::
          {:ok, tool()}
          | {:error, :pg_restore_missing | :pg_restore_too_old | :pg_restore_version_unknown}
  def tool(name) do
    case System.find_executable(name) do
      nil -> {:error, :pg_restore_missing}
      exe -> exe |> Path.expand() |> versioned()
    end
  end

  defp versioned(exe) do
    with {:ok, text} <- Reader.read(exe, ["--version"], @version_limits),
         [_, digits] <- Regex.run(~r/\Apg_restore \(PostgreSQL\) (\d{1,3})(?!\d)/, text) do
      case String.to_integer(digits) do
        major when major >= @min_major -> {:ok, %{exe: exe, major: major}}
        _older -> {:error, :pg_restore_too_old}
      end
    else
      _failed_or_unknown -> {:error, :pg_restore_version_unknown}
    end
  end

  @doc "What the archive's table of contents says. `limits` are the `Reader`'s."
  @spec contents(tool(), source(), keyword()) ::
          {:ok, contents()} | {:error, Reader.error() | :input_failed}
  def contents(tool, source, limits) do
    with {:ok, listing} <- read(tool, ["--list"], source, limits) do
      {:ok,
       %{
         source_major: ArchiveHeader.source_major(listing),
         format: ArchiveHeader.format(listing),
         extensions: ArchiveHeader.extensions(listing)
       }}
    end
  end

  @doc "The migration versions recorded in the archive. `limits` are the `Reader`'s."
  @spec versions(tool(), source(), keyword()) ::
          {:ok, MapSet.t(non_neg_integer())}
          | {:error, Reader.error() | :input_failed | :versions_unreadable}
  def versions(tool, source, limits) do
    args = ["--data-only", "--schema=public", "--table=schema_migrations", "--file=-"]
    with {:ok, text} <- read(tool, args, source, limits), do: parse(text)
  end

  # The archive is the last argument, or standard input when there is none.
  defp read(tool, args, {:stdin, input}, limits),
    do: Reader.read_stdin(tool.exe, args, input, limits)

  defp read(tool, args, path, limits) when is_binary(path),
    do: Reader.read(tool.exe, args ++ [Path.expand(path)], limits)

  # The output ends with a newline, so its last piece is empty. One that was
  # cut short has no such piece, and is refused.
  defp parse(text) do
    with ["" | reversed] <- text |> :binary.split("\n", [:global]) |> Enum.reverse(),
         {before, [@copy | block]} <-
           reversed |> Enum.reverse() |> Enum.split_while(&(&1 != @copy)),
         {rows, ["\\." | rest]} <- Enum.split_while(block, &(&1 != "\\.")),
         true <- Enum.all?(before, &surrounding?/1) and Enum.all?(rest, &surrounding?/1),
         {:ok, versions} <- rows(rows) do
      {:ok, versions}
    else
      _anything_else -> {:error, :versions_unreadable}
    end
  end

  defp rows(rows) do
    Enum.reduce_while(rows, {:ok, MapSet.new()}, fn row, {:ok, seen} ->
      with [_, digits] <- Regex.run(@row, row),
           version when version <= @max_version <- String.to_integer(digits),
           false <- MapSet.member?(seen, version) do
        {:cont, {:ok, MapSet.put(seen, version)}}
      else
        _not_a_row -> {:halt, :error}
      end
    end)
  end

  defp surrounding?(""), do: true
  defp surrounding?("--" <> _comment), do: true
  defp surrounding?(@search_path), do: true

  defp surrounding?(line),
    do: line =~ ~r/\A(?:SET [a-z_]+ = [A-Za-z0-9_']+;|\\(?:un)?restrict [A-Za-z0-9]+)\z/
end
