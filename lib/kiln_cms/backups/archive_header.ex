defmodule KilnCMS.Backups.ArchiveHeader do
  @moduledoc """
  What a `pg_dump` archive's table of contents (`pg_restore --list`) says about
  the archive. Pure: it parses text the caller already has.

  Shared by the demo reset (`KilnCMS.Demo.Restore`) and the restore preflight
  (`KilnCMS.Backups.Restore.Archive`, part of #2226). `source_database/1`
  returns the name as the list has it; `extensions/1` checks its names.
  """

  @doc """
  The database an archive was dumped from, from its `--list` header, or `nil`.
  """
  @spec source_database(String.t()) :: String.t() | nil
  def source_database(listing) do
    case Regex.run(~r/^;\s+dbname:\s*(\S+)\s*$/m, listing) do
      [_, name] -> name
      _ -> nil
    end
  end

  @doc """
  The major version of the server the archive was dumped from, or `:unknown`
  unless the header says it exactly once. The header is the `;` lines before
  the first entry, so a later line can't change it.
  """
  @spec source_major(binary()) :: pos_integer() | :unknown
  def source_major(listing) do
    case header_values(listing, "Dumped from database version") do
      [value] -> major(value)
      _none_or_several -> :unknown
    end
  end

  @doc "`:custom` for a custom-format archive, else `:other` (or `:unknown`)."
  @spec format(binary()) :: :custom | :other | :unknown
  def format(listing) do
    case header_values(listing, "Format") do
      ["CUSTOM"] -> :custom
      [_other] -> :other
      _none_or_several -> :unknown
    end
  end

  @doc """
  The extensions the archive creates, sorted, or `:unknown` when any entry has
  a name other than letters, digits, `_` and `-`.
  """
  @spec extensions(binary()) :: {:ok, [String.t()]} | :unknown
  def extensions(listing) do
    entries = for line <- lines(listing), line =~ ~r/\A\d+; \d+ \d+ EXTENSION /, do: line

    names =
      for entry <- entries,
          [_, name] <- [
            Regex.run(~r/\A\d+; \d+ \d+ EXTENSION - ([A-Za-z0-9_-]{1,63}) \S*\z/, entry)
          ],
          do: name

    if length(names) == length(entries),
      do: {:ok, names |> Enum.uniq() |> Enum.sort()},
      else: :unknown
  end

  # The `name: value` lines of the header, values trimmed.
  defp header_values(listing, name) do
    prefix = name <> ":"

    for ";" <> rest <- listing |> lines() |> Enum.take_while(&String.starts_with?(&1, ";")),
        text = String.trim_leading(rest, " "),
        String.starts_with?(text, prefix),
        do: text |> String.replace_prefix(prefix, "") |> String.trim(" ")
  end

  defp major(value) do
    case Regex.run(~r/\A(\d{1,3})(?!\d)/, value) do
      [_, digits] -> String.to_integer(digits)
      nil -> :unknown
    end
  end

  defp lines(listing), do: :binary.split(listing, "\n", [:global])
end
