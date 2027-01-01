defmodule Mix.Tasks.Kiln.Export.Content do
  @shortdoc "Export content to a portable JSON envelope"

  @moduledoc """
  Dump content to the portable JSON envelope `mix kiln.import.content` loads
  (#487).

      mix kiln.export.content --out content.json
      mix kiln.export.content --type post --state published --out posts.json

  Contrast `mix kiln.export.static`, which renders the *site*. This exports the
  content itself — blocks, taxonomy, SEO fields and a media manifest — so it
  can be loaded into another Kiln instance, seeded into staging, or kept as a
  portable copy that does not depend on this database.

  ## Options

      --out FILE         write here (default: stdout)
      --format FORMAT    json (default) | csv. CSV needs exactly one --type and
                         refuses a type whose records carry prose blocks.
      --type NAME        export only this type; repeatable
      --state STATE      draft | in_review | published | archived; repeatable
                         (default: every state)
      --locale LOCALE    restrict to one locale
      --limit N          at most N records per type
      --actor EMAIL      read as this user (default: the first admin)
      --org SLUG         export this organization (default: the default org)

  Reads run under the actor's own policies, so the envelope contains exactly
  what that user could have read through the UI — an export is not a way around
  authorization.

  With no `--state`, a record in a state this release does not know (a newer
  release wrote it) is left out, and the task prints a warning on stderr with
  the count per type. The JSON header carries the same counts
  (`kiln_export.left_out_unknown_state`).
  """

  use Mix.Task

  alias KilnCMS.CMS.Content
  alias KilnCMS.Portability.CLI
  alias KilnCMS.Portability.CSV
  alias KilnCMS.Portability.Export

  @requirements ["app.start"]

  @switches [
    out: :string,
    format: :string,
    type: :keep,
    state: :keep,
    locale: :string,
    limit: :integer,
    actor: :string,
    org: :string
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, _args} = OptionParser.parse!(argv, strict: @switches)

    types =
      case Keyword.get_values(opts, :type) do
        [] -> :all
        list -> list
      end

    scope =
      case CLI.scope(opts, &Mix.shell().info(&1)) do
        {:ok, scope} -> scope
        {:error, message} -> Mix.raise(message)
      end

    export_opts =
      scope ++
        maybe(:states, states(opts)) ++
        maybe(:locale, opts[:locale]) ++
        maybe(:limit, opts[:limit])

    case format(opts) do
      :json ->
        with {:ok, envelope} <- Export.run(types, export_opts),
             {:ok, json} <- Export.encode(envelope) do
          emit(json, opts[:out])
          warn_left_out(envelope)
        else
          {:error, reason} -> Mix.raise("Export failed: #{inspect(reason)}")
        end

      :csv ->
        emit_csv(types, export_opts, opts[:out])
    end
  end

  defp format(opts) do
    case opts[:format] do
      nil -> :json
      "json" -> :json
      "csv" -> :csv
      other -> Mix.raise("unknown --format #{inspect(other)} (expected json or csv)")
    end
  end

  # One type per file: a CSV has one header row, so a file mixing posts and
  # recipes cannot describe both.
  defp emit_csv([type], export_opts, out) do
    {:ok, envelope} = Export.run([type], export_opts)

    case CSV.encode(envelope["records"], type, export_opts) do
      {:ok, csv} ->
        emit(csv, out)
        warn_left_out(envelope)

      {:error, {:has_blocks, slugs}} ->
        Mix.raise("""
        #{length(slugs)} record(s) of #{type} carry a block body, which CSV cannot
        represent: #{Enum.take(slugs, 5) |> Enum.join(", ")}#{if length(slugs) > 5, do: " …"}

        Flattening prose to a cell loses its structure, and re-importing that
        file would silently delete the formatting. Use --format json for this
        type.
        """)
    end
  end

  defp emit_csv(_types, _export_opts, _out) do
    Mix.raise("--format csv needs exactly one --type (a CSV has one header row)")
  end

  # Stderr, since the JSON or CSV may be going to stdout. For a CSV, which has no
  # header to carry the counts, it is the only word of it.
  defp warn_left_out(envelope) do
    counts = Export.left_out_unknown_state(envelope)

    if counts != %{} do
      total = counts |> Map.values() |> Enum.sum()
      per_type = Enum.map_join(Enum.sort(counts), ", ", fn {type, n} -> "#{type}: #{n}" end)

      Mix.shell().error(
        "Warning: left out #{total} record(s) in a state this release of Kiln does not know " <>
          "(#{per_type}). A newer release wrote them; export them with that release."
      )
    end
  end

  # Matched as strings rather than `String.to_existing_atom/1`: that
  # raised a bare ArgumentError on a typo, and — worse — let any word that
  # happened to be an atom elsewhere (`--state admin`) through to the filter,
  # where it matched nothing and the task wrote an empty export and exited 0.
  defp states(opts) do
    case Keyword.get_values(opts, :state) do
      # Not named, so `Export` takes every state and counts what it can't carry.
      [] -> nil
      list -> Enum.map(list, &state!/1)
    end
  end

  defp state!(name) do
    states = Content.states()

    Enum.find(states, &(Atom.to_string(&1) == name)) ||
      Mix.raise("unknown --state #{inspect(name)} (expected one of: #{Enum.join(states, ", ")})")
  end

  defp emit(json, nil), do: IO.puts(json)

  # The path is an operator's own `--out` argument.
  # sobelow_skip ["Traversal.FileModule"]
  defp emit(json, path) do
    File.write!(path, json)
    Mix.shell().info("Wrote #{byte_size(json)} bytes to #{path}")
  end

  defp maybe(_key, nil), do: []
  defp maybe(key, value), do: [{key, value}]
end
