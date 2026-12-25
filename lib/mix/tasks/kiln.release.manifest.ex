defmodule Mix.Tasks.Kiln.Release.Manifest do
  @moduledoc """
  Prints the release manifest for a tag, or says why it cannot be built.

  The manifest is the signed document an updater reads before it upgrades a
  site: whether the release is a security fix, whether it may be applied
  unattended, which versions it can be rolled back to, and what it asks of the
  operator (ADR 0121). `Kiln.Release.Manifest` has the format and says where
  each field comes from. `.github/workflows/release.yml` runs this task for
  the pushed tag and attests the output to the image's digest.

  ## Usage

      mix kiln.release.manifest                       # the version in mix.exs
      mix kiln.release.manifest --tag v1.19.0
      mix kiln.release.manifest --tag v1.19.0 --out manifest.json

  Run it before tagging: a release whose manifest cannot be built stops in the
  release workflow, after the tag is public.

  ## Options

    * `--tag` — the release tag. It must name the version in `mix.exs`, so a
      manifest is never built from another release's tree. Default: that
      version.
    * `--out` — write the JSON to this file instead of printing it.
    * `--released-at` — an ISO-8601 time; default now. `auto_apply.not_before`
      is counted from it.
    * `--changelog` — default `CHANGELOG.md`.
    * `--declarations` — default `rel/release_manifest.exs`.
    * `--repo` — `owner/name` for `notes_url`; a fork passes its own.
  """
  @shortdoc "Builds the release manifest an updater reads (ADR 0121)"

  use Mix.Task

  alias Kiln.Release.Manifest

  @switches [
    tag: :string,
    out: :string,
    released_at: :string,
    changelog: :string,
    declarations: :string,
    repo: :string
  ]

  @impl Mix.Task
  def run(argv) do
    {opts, rest, invalid} = OptionParser.parse(argv, strict: @switches)

    if invalid != [] or rest != [] do
      Mix.raise("kiln.release.manifest: unknown argument(s) #{inspect(invalid ++ rest)}")
    end

    project_version = Mix.Project.config()[:version]
    tag = opts[:tag] || "v" <> project_version
    declarations_path = opts[:declarations] || Manifest.declarations_path()

    with {:ok, version} <- Manifest.parse_tag(tag),
         :ok <- same_version(version, project_version),
         {:ok, released_at} <- released_at(opts[:released_at]),
         {:ok, changelog} <- read(opts[:changelog] || "CHANGELOG.md"),
         {:ok, declarations} <- Manifest.read_declarations(declarations_path),
         {:ok, manifest} <-
           Manifest.build(
             tag,
             [changelog: changelog, declarations: declarations, released_at: released_at] ++
               Keyword.take(opts, [:repo])
           ) do
      write(Manifest.encode!(manifest), opts[:out])
    else
      {:error, messages} ->
        Mix.raise("""
        kiln.release.manifest: no manifest for #{tag}.

        #{messages |> List.wrap() |> Enum.map_join("\n", &("  - " <> &1))}

        See docs/releasing.md, "The release manifest".
        """)
    end
  end

  defp same_version(version, project_version) do
    if to_string(version) == project_version,
      do: :ok,
      else:
        {:error,
         "the tag names #{version} but mix.exs is at #{project_version}; " <>
           "build the manifest from the release's own commit"}
  end

  defp released_at(nil), do: {:ok, DateTime.utc_now()}

  defp released_at(raw) do
    case DateTime.from_iso8601(raw) do
      {:ok, at, _offset} -> {:ok, at}
      _ -> {:error, "--released-at #{inspect(raw)} is not an ISO-8601 time"}
    end
  end

  defp read(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, reason} -> {:error, "cannot read #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp write(json, nil), do: Mix.shell().info(String.trim_trailing(json))

  defp write(json, path) do
    File.write!(path, json)
    Mix.shell().info("kiln.release.manifest: wrote #{path}")
  end
end
