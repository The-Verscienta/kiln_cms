defmodule KilnCMS.Backups.Restore.Report do
  @moduledoc """
  A restore preflight's result (part of #2226), as text and as the keys
  `bin/backup preflight --json` adds. Keys are only ever added.

  There are three sections, each `blocked`, `incomplete` or
  `no_blockers_found`. No value says "ready", "safe" or "compatible",
  because nothing was restored. `ok?/1` looks only at the `backup` section
  and whether the checks finished (`exit_meaning/0`).

  Every name shown goes through `escape/1`.
  """

  alias KilnCMS.Backups.Restore.{Rules, Set}
  alias KilnCMS.Backups.Run

  @sections [:backup, :runbook, :in_app]

  @exit_meaning "Exit 0 and JSON \"ok\" mean only that the checks finished and the backup " <>
                  "section is neither blocked nor incomplete. They don't mean that a restore " <>
                  "will work, and the runbook and in-app sections never change them."

  @risks "Remaining risks: a command it starts could still create an empty file. It turns " <>
           "off Erlang's crash file before it reads a backup, and bin/backup also turns off " <>
           "core files. A core file or crash reporter could still save part of a backup if " <>
           "the operating system stops it, because turning off core files doesn't stop every " <>
           "crash reporter, and mix kiln.backup.preflight doesn't turn off core files. Turn " <>
           "off crash files, core files and crash reporters on the server. Only someone with " <>
           "access to the server can run this, so remote users can't trigger any of it."

  @type verdict :: %{
          result: Rules.verdict(),
          counts: %{
            ok: non_neg_integer(),
            warn: non_neg_integer(),
            block: non_neg_integer(),
            unknown: non_neg_integer()
          }
        }

  @type t :: %{
          checks_finished: boolean(),
          in_app_restore_available: false,
          backup: verdict(),
          runbook: verdict(),
          in_app: verdict(),
          unknown_count: non_neg_integer(),
          set: map(),
          components: [:db | :media],
          checks: [Rules.check()],
          facts: map()
        }

  @doc "What exit 0 and JSON `ok` mean. Help, the text output and the guide all say this."
  @spec exit_meaning() :: String.t()
  def exit_meaning, do: @exit_meaning

  @doc "The risks that remain. Help, the Mix task and the guide all say this."
  @spec risks() :: String.t()
  def risks, do: @risks

  @doc "The report for what `KilnCMS.Backups.Restore.Preflight` found."
  @spec build(map()) :: t()
  def build(%{checks: checks} = found) do
    sections =
      Map.new(@sections, fn section ->
        own = Enum.filter(checks, &(&1.section == section))
        {section, %{result: Rules.section(own), counts: counts(own)}}
      end)

    Map.merge(sections, %{
      checks_finished: found.checks_finished,
      in_app_restore_available: false,
      unknown_count: Enum.count(checks, &(not &1.known)),
      set: set(found),
      components: found.components,
      checks: checks,
      facts: found.facts
    })
  end

  defp counts(checks) do
    Map.new([:ok, :warn, :block, :unknown], fn result ->
      {result, Enum.count(checks, &(&1.result == result))}
    end)
  end

  defp set(%{set: nil} = found),
    do: %{stamp: found.stamp, source: nil, evidence: %{}, run: run(found.run, %{})}

  defp set(%{set: %Set{} = set} = found) do
    chosen =
      for kind <- found.components, {:ok, component} <- [set.components[kind]], into: %{} do
        {kind, component}
      end

    %{
      stamp: set.stamp,
      source: set.source,
      evidence: Map.new(chosen, fn {kind, component} -> {kind, component.evidence} end),
      run: run(found.run, chosen)
    }
  end

  defp run(nil, _components), do: nil

  # `recorded_verified` is history: nothing decides by it.
  defp run(%Run{} = run, components) do
    %{
      id: run.id,
      status: run.status,
      origin: run.origin,
      recorded_verified:
        Map.new(components, fn {kind, component} -> {kind, component.recorded_verified} end)
    }
  end

  @doc "Whether the command exits 0 (see `exit_meaning/0`)."
  @spec ok?(t() | map()) :: boolean()
  def ok?(%{checks_finished: finished?, backup: %{result: result}}),
    do: finished? and result == :no_blockers_found

  ## JSON

  @doc "The command's own JSON keys."
  @spec data(t()) :: map()
  def data(report) do
    report
    |> Map.take([
      :checks_finished,
      :in_app_restore_available,
      :backup,
      :runbook,
      :in_app,
      :unknown_count,
      :set,
      :components
    ])
    |> Map.merge(%{
      checks: Enum.map(report.checks, &check_data/1),
      facts: facts(report.facts),
      exit_meaning: @exit_meaning
    })
  end

  defp check_data(check),
    do: %{check | values: Enum.map(check.values, &shown/1), file: check.file && shown(check.file)}

  # Each fact is `known`, its `value`, and why when it isn't known.
  defp facts(facts) do
    %{
      pg_restore_major: fact(facts.pg_restore),
      archive: archive(facts.archive),
      database:
        facts.database
        |> Map.new(fn {name, value} -> {name, fact(value)} end)
        |> count_migrations(),
      backup_directory_free_bytes: fact(facts.free_bytes),
      media: facts.media
    }
  end

  # How many, not a list of hundreds: the checks name any that differ.
  defp count_migrations(%{migrations: %{value: %MapSet{} = versions} = fact} = database),
    do: %{database | migrations: %{fact | value: MapSet.size(versions)}}

  defp count_migrations(database), do: database

  defp archive({:ok, contents}) do
    %{
      source_major: fact(contents.source_major),
      format: fact(contents.format),
      extensions: fact(contents.extensions)
    }
  end

  defp archive({:error, code}),
    do: Map.new([:source_major, :format, :extensions], &{&1, fact({:error, code})})

  defp fact({:ok, value}), do: known(value)
  defp fact({:error, code}), do: %{known: false, value: nil, code: code}
  defp fact(:unknown), do: %{known: false, value: nil, code: :unknown}
  defp fact(value), do: known(value)

  defp known(value), do: %{known: true, value: shown(value), code: nil}

  # Strings are escaped wherever they are; sets and numbers are left alone.
  defp shown(text) when is_binary(text), do: escape(text)
  defp shown(list) when is_list(list), do: Enum.map(list, &shown/1)
  defp shown(%MapSet{} = set), do: set
  defp shown(%{} = map), do: Map.new(map, fn {key, value} -> {key, shown(value)} end)
  defp shown(other), do: other

  ## Text

  @doc "The report as text for an operator."
  @spec text(t()) :: iodata()
  def text(report) do
    [
      "Preflight of backup ",
      escape(report.set.stamp),
      ", in this backup directory. It restores nothing and is " <>
        "designed not to change anything.\n",
      source_text(report.set),
      unfinished(report),
      "\n",
      section_text(report, :backup, ["Backup: ", verdict(report.backup)]),
      section_text(report, :runbook, [
        "Runbook (scripts/restore.sh): ",
        verdict(report.runbook)
      ]),
      section_text(report, :in_app, [
        "In-app restore: not available in this release (",
        verdict(report.in_app),
        ")"
      ]),
      facts_text(data(report).facts),
      "\n#{report.unknown_count} unknown. An unknown check wasn't passed.\n",
      @exit_meaning,
      "\n"
    ]
  end

  defp source_text(%{source: nil}), do: ""

  defp source_text(%{source: source, evidence: evidence, run: run}) do
    from = if source == :run, do: "its run (#{run.status})", else: "its files; no run was used"

    checked =
      Enum.map_join(Enum.sort(evidence), ", ", fn
        {kind, :run} -> "#{kind} against the run's checksums"
        {kind, :sidecar} -> "#{kind} against its sidecar"
      end)

    ["From ", from, ".", if(checked == "", do: "", else: [" Checked: ", checked, "."]), "\n"]
  end

  defp unfinished(%{checks_finished: true}), do: ""

  defp unfinished(report) do
    [
      "The checks didn't finish: the run's record or the database couldn't be read.",
      if(hashed?(report), do: " Files were still checked.", else: ""),
      "\n"
    ]
  end

  # Whether a data file was read to its end: one that's missing, refused or
  # unreadable wasn't.
  defp hashed?(report) do
    Enum.any?(
      report.checks,
      &(&1.id == :sha256 and &1.code in [:checksum_matches, :checksum_changed, :no_checksum])
    )
  end

  defp verdict(%{result: :no_blockers_found}), do: "no blockers found"
  defp verdict(%{result: result}), do: Atom.to_string(result)

  defp section_text(report, section, title) do
    lines = for check <- report.checks, check.section == section, do: check_text(check)
    [title, "\n", lines, "\n"]
  end

  defp check_text(check) do
    name =
      case {check.file, check.component} do
        {nil, nil} -> ""
        {nil, component} -> "#{component}: "
        {file, _component} -> escape(file) <> ": "
      end

    ["  ", pad(check.result, 8), pad(check.id, 20), name, check.detail, values(check), "\n"]
  end

  defp values(%{values: [], count: nil}), do: ""
  defp values(%{values: [], count: count}), do: " (#{count})"

  defp values(%{values: values, count: count}) do
    more = if count > length(values), do: ", and #{count - length(values)} more", else: ""
    " (#{Enum.map_join(values, ", ", &escape(to_string(&1)))}#{more})"
  end

  defp facts_text(facts) do
    database = facts.database

    [
      "Facts\n",
      fact_text("pg_restore major version", facts.pg_restore_major),
      fact_text("dump's server major version", facts.archive.source_major),
      fact_text("dump's extensions", facts.archive.extensions),
      fact_text("app's server", database.server),
      fact_text("app's database encoding", database.encoding),
      fact_text("app's database bytes", database.size_bytes),
      fact_text("extensions installed", database.extensions_installed),
      fact_text("migrations applied", database.migrations),
      fact_text("free bytes here", facts.backup_directory_free_bytes),
      "  ",
      pad("media storage", 29),
      "#{facts.media.storage}, #{facts.media.layout}\n"
    ]
  end

  defp fact_text(name, %{known: true, value: value}),
    do: ["  ", pad(name, 29), value_text(value), "\n"]

  defp fact_text(name, %{code: code}), do: ["  ", pad(name, 29), "unknown (#{code})\n"]

  defp value_text([]), do: "none"
  defp value_text(list) when is_list(list), do: Enum.join(list, ", ")

  defp value_text(%{} = map),
    do: map |> Enum.sort() |> Enum.map_join(", ", fn {key, value} -> "#{key} #{value}" end)

  defp value_text(value), do: to_string(value)

  defp pad(value, width), do: value |> to_string() |> String.pad_trailing(width)

  @doc """
  `text` with nothing in it that could act on a terminal, start a new line or
  change the reading order: control characters, line and paragraph separators,
  direction overrides and bytes that aren't valid UTF-8 are written out.
  """
  @spec escape(binary()) :: String.t()
  def escape(text) when is_binary(text), do: escape(text, "")

  defp escape("", acc), do: acc
  defp escape("\n" <> rest, acc), do: escape(rest, acc <> "\\n")
  defp escape("\r" <> rest, acc), do: escape(rest, acc <> "\\r")
  defp escape("\t" <> rest, acc), do: escape(rest, acc <> "\\t")
  defp escape("\e" <> rest, acc), do: escape(rest, acc <> "\\e")
  defp escape("\0" <> rest, acc), do: escape(rest, acc <> "\\0")
  defp escape("\d" <> rest, acc), do: escape(rest, acc <> "\\d")

  defp escape(<<char::utf8, rest::binary>>, acc)
       when char < 0x20 or char in 0x80..0x9F or char in 0x200B..0x200F or
              char in 0x2028..0x202E or char in 0x2060..0x206F or char == 0xFEFF,
       do: escape(rest, acc <> "\\x{" <> Integer.to_string(char, 16) <> "}")

  defp escape(<<char::utf8, rest::binary>>, acc), do: escape(rest, <<acc::binary, char::utf8>>)

  defp escape(<<byte, rest::binary>>, acc),
    do: escape(rest, acc <> "\\x" <> Base.encode16(<<byte>>))
end
