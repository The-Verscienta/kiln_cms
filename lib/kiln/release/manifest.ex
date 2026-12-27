defmodule Kiln.Release.Manifest do
  @moduledoc """
  Builds the release manifest: the one document an updater believes about a
  release (ADR 0121).

  `.github/workflows/release.yml` builds it with `mix kiln.release.manifest`
  and attests it to the image's digest, so it is covered by the same signature
  as the image. It says what an updater needs to decide and cannot work out
  for itself:

      {
        "schema": 1,
        "version": "1.18.2",
        "released_at": "2027-01-06T14:00:00Z",
        "security": {"fix": true, "advisories": ["GHSA-xxxx-xxxx-xxxx"]},
        "auto_apply": {
          "from": ">= 1.18.0 and < 1.18.2",
          "not_before": "2027-01-06T20:00:00Z"
        },
        "rollback_to": ">= 1.18.0 and < 1.18.2",
        "operator_action": [{"since": "1.18.1", "summary": "…"}],
        "notes_url": "https://github.com/The-Verscienta/kiln_cms/releases/tag/v1.18.2"
      }

  `auto_apply` and `rollback_to` are left out when the release declares none.
  An updater reads a missing `auto_apply` as "never unattended" and a missing
  `rollback_to` as "no automatic way back".

  ## Where each field comes from

  Two files, both in the tree the tag points at.

  **`CHANGELOG.md`**, the release's own section:

    * `security.fix` is true when the section has a `### Security` heading;
    * `security.advisories` are the `GHSA-…` identifiers the section names.

  **`rel/release_manifest.exs`**, the declarations a person writes. It is a
  map of version to what that release declares:

      %{
        "1.19.0" => %{
          operator_action: ["Add the readback queue if you keep your own Oban queues list"],
          rollback_to: ">= 1.18.0 and < 1.19.0"
        },
        "1.19.1" => %{auto_apply: true}
      }

    * `:operator_action` is a list of one-line summaries of what an operator
      must do beyond swapping the image. `[]` says "nothing". **A minor or
      major release must say one or the other**: a missing decision fails the
      build. A patch may leave it out, which means `[]`.
    * `:rollback_to` is a version requirement naming the releases an updater
      may return to by swapping the image back. It is written from the
      release's "Rolling back past …" notes and cannot be derived: see
      "Rollback" in `docs/plans/2026-12-24-one-button-upgrade.md`.
    * `:auto_apply` is `true`, or `%{from: requirement, delay_hours: n}`.
      `true` means every earlier patch of the same minor, after
      `default_delay_hours/0`. Only a final patch release that is a security
      fix and asks nothing of the operator may declare it.
    * `:security` and `:advisories` override what the changelog says, for a
      `### Security` section that holds hardening and no fix, or an advisory
      the section does not name.

  Every default is the careful one. A release with no entry gets no
  `auto_apply` and no `rollback_to`, so a forgotten field makes an updater do
  less, never more.

  ## `operator_action` is cumulative

  An updater compares the manifest of the *target* with the version it is
  running, and it may be several patches behind. So the manifest carries every
  declared action from the first release of the previous minor up to this
  release, each with the version that introduced it (`since`). The updater
  considers the entries newer than what it runs.
  """

  @schema 1
  @default_delay_hours 6
  @default_repo "The-Verscienta/kiln_cms"
  @entry_keys [:operator_action, :rollback_to, :auto_apply, :security, :advisories]
  @auto_apply_keys [:from, :delay_hours]
  @advisory ~r/GHSA(?:-[23456789cfghjmpqrvwx]{4}){3}/

  @typedoc "What `rel/release_manifest.exs` holds: version string to declarations."
  @type declarations :: %{optional(String.t()) => map()}

  @doc "The delay before a release declared `auto_apply: true` may spread."
  @spec default_delay_hours() :: pos_integer()
  def default_delay_hours, do: @default_delay_hours

  @doc "Where the declarations live, relative to the repository root."
  @spec declarations_path() :: String.t()
  def declarations_path, do: "rel/release_manifest.exs"

  @doc """
  Reads a declarations file: `{:ok, map}`, or `{:error, message}` when it is
  missing, does not parse, or is not a literal map.

  The file is read as data and never evaluated: it may hold maps, lists,
  strings, atoms, numbers and booleans, and nothing that runs. The release
  build reads it from whatever commit was tagged, before anyone has approved
  the run.
  """
  @spec read_declarations(Path.t()) :: {:ok, declarations()} | {:error, String.t()}
  # The path is the release build's own argument, never a request's.
  # sobelow_skip ["Traversal.FileModule"]
  def read_declarations(path) do
    with {:ok, source} <- File.read(path),
         {:ok, quoted} <- Code.string_to_quoted(source, file: path),
         {:ok, %{} = map} <- literal(quoted) do
      {:ok, map}
    else
      {:error, reason} when is_atom(reason) ->
        {:error, "cannot read #{path}: #{:file.format_error(reason)}"}

      {:error, {meta, message, token}} ->
        {:error, "#{path}:#{meta[:line]}: #{inspect(message)} #{inspect(token)}"}

      {:ok, other} ->
        {:error, "#{path} must hold a map of version to declarations, got: #{inspect(other)}"}

      :error ->
        {:error,
         "#{path} may hold only literal maps, lists, strings, atoms, numbers and booleans"}
    end
  end

  defp literal({:%{}, _meta, pairs}) when is_list(pairs) do
    pairs
    |> Enum.reduce_while({:ok, %{}}, fn
      {key, value}, {:ok, acc} ->
        with {:ok, key} <- literal(key), {:ok, value} <- literal(value) do
          {:cont, {:ok, Map.put(acc, key, value)}}
        else
          :error -> {:halt, :error}
        end

      _other, _acc ->
        {:halt, :error}
    end)
  end

  defp literal(list) when is_list(list) do
    list
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case literal(item) do
        {:ok, value} -> {:cont, {:ok, [value | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, items} -> {:ok, Enum.reverse(items)}
      :error -> :error
    end
  end

  defp literal({key, value}) do
    with {:ok, key} <- literal(key), {:ok, value} <- literal(value), do: {:ok, {key, value}}
  end

  defp literal(term) when is_binary(term) or is_atom(term) or is_number(term), do: {:ok, term}
  defp literal(_quoted), do: :error

  @doc """
  Builds the manifest for `tag` (`"v1.18.2"`, or the bare version).

  Options:

    * `:changelog` — the text of `CHANGELOG.md` (required);
    * `:declarations` — the map from `read_declarations/1` (required);
    * `:released_at` — a `DateTime` (required);
    * `:repo` — `owner/name` for `notes_url` (default the canonical repo).

  Returns `{:ok, manifest}` with string keys, ready to encode, or
  `{:error, [message]}` naming everything that is wrong.
  """
  @spec build(String.t(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def build(tag, opts) do
    changelog = Keyword.fetch!(opts, :changelog)
    declarations = Keyword.fetch!(opts, :declarations)
    released_at = opts |> Keyword.fetch!(:released_at) |> DateTime.truncate(:second)
    repo = Keyword.get(opts, :repo, @default_repo)

    with {:ok, version} <- parse_tag(tag),
         :ok <- check_declarations(declarations) do
      # A release candidate is judged by what the release it leads to declares.
      entry = Map.get(declarations, to_string(final(version)))
      section = changelog_section(changelog, version)
      security = security(entry, section)
      actions = operator_actions(declarations, version)

      errors =
        decision_errors(version, entry) ++
          section_errors(version, section) ++
          rollback_errors(version, entry) ++
          auto_apply_errors(version, entry, security, actions)

      case errors do
        [] ->
          {:ok,
           %{
             "schema" => @schema,
             "version" => to_string(version),
             "released_at" => DateTime.to_iso8601(released_at),
             "security" => security,
             "operator_action" => actions,
             "notes_url" => "https://github.com/#{repo}/releases/tag/v#{version}"
           }
           |> put_present("rollback_to", entry[:rollback_to])
           |> put_present("auto_apply", auto_apply(version, entry, released_at))}

        errors ->
          {:error, errors}
      end
    else
      {:error, message} when is_binary(message) -> {:error, [message]}
      {:error, messages} -> {:error, messages}
    end
  end

  @doc "Encodes a manifest as the JSON the release workflow attests."
  @spec encode!(map()) :: String.t()
  def encode!(manifest), do: Jason.encode!(manifest, pretty: true) <> "\n"

  @doc """
  The version a tag names: `{:ok, %Version{}}` for `v1.2.3`, `1.2.3` or a
  pre-release of either, `{:error, message}` otherwise.
  """
  @spec parse_tag(String.t()) :: {:ok, Version.t()} | {:error, String.t()}
  def parse_tag(tag) when is_binary(tag) do
    case Version.parse(String.trim_leading(String.trim(tag), "v")) do
      {:ok, %Version{build: nil} = version} -> {:ok, version}
      _ -> {:error, "#{inspect(tag)} is not a release tag (vX.Y.Z or vX.Y.Z-rc.N)"}
    end
  end

  ## The changelog

  # The release's own section of CHANGELOG.md, or nil. A pre-release's entries
  # are still under [Unreleased].
  defp changelog_section(changelog, %Version{pre: pre} = version) do
    heading = if pre == [], do: to_string(version), else: "Unreleased"
    pattern = ~r/^## \[#{Regex.escape(heading)}\][^\n]*\n/m

    case Regex.split(pattern, changelog, parts: 2) do
      [_before, rest] -> rest |> String.split(~r/^## /m, parts: 2) |> hd()
      _ -> nil
    end
  end

  defp section_errors(%Version{} = version, nil),
    do: ["CHANGELOG.md has no section for #{version}"]

  defp section_errors(_version, _section), do: []

  defp security(entry, section) do
    section = section || ""
    derived_fix = Regex.match?(~r/^### Security[ \t]*$/m, section)

    derived_advisories =
      @advisory |> Regex.scan(section) |> List.flatten() |> Enum.uniq() |> Enum.sort()

    advisories =
      case entry do
        %{advisories: list} when is_list(list) -> Enum.sort(Enum.uniq(list))
        _ -> derived_advisories
      end

    fix =
      case entry do
        %{security: fix} when is_boolean(fix) -> fix
        _ -> derived_fix
      end

    %{"fix" => fix, "advisories" => advisories}
  end

  ## Declarations

  defp check_declarations(declarations) do
    errors =
      Enum.flat_map(declarations, fn
        {version, %{} = entry} when is_binary(version) ->
          version_errors(version) ++ entry_errors(version, entry)

        {version, entry} ->
          [
            "declaration #{inspect(version)} => #{inspect(entry)} is not a version string to a map"
          ]
      end)

    if errors == [], do: :ok, else: {:error, Enum.sort(errors)}
  end

  defp version_errors(version) do
    case Version.parse(version) do
      {:ok, %Version{pre: [], build: nil}} -> []
      _ -> ["declaration #{inspect(version)}: the key must be a final version, like \"1.19.0\""]
    end
  end

  defp entry_errors(version, entry) do
    unknown =
      for key <- Map.keys(entry), key not in @entry_keys do
        "declaration #{version}: unknown key #{inspect(key)} " <>
          "(known: #{Enum.map_join(@entry_keys, ", ", &inspect/1)})"
      end

    unknown ++
      action_shape_errors(version, entry) ++
      type_error(version, entry, :security, &is_boolean/1, "true or false") ++
      type_error(version, entry, :advisories, &advisory_list?/1, "a list of GHSA identifiers") ++
      type_error(version, entry, :rollback_to, &is_binary/1, "a version requirement string") ++
      type_error(version, entry, :auto_apply, &auto_apply_shape?/1, auto_apply_shape())
  end

  defp action_shape_errors(version, %{operator_action: actions}) do
    if is_list(actions) and Enum.all?(actions, &summary?/1),
      do: [],
      else: [
        "declaration #{version}: :operator_action must be a list of one-line summaries " <>
          "(or [] for none)"
      ]
  end

  defp action_shape_errors(_version, _entry), do: []

  defp summary?(text),
    do: is_binary(text) and String.trim(text) != "" and not String.contains?(text, "\n")

  defp advisory_list?(list),
    do:
      is_list(list) and
        Enum.all?(list, &(is_binary(&1) and Regex.match?(~r/\A#{@advisory.source}\z/, &1)))

  defp auto_apply_shape, do: "true, false, or %{from: requirement, delay_hours: n}"

  defp auto_apply_shape?(value) when is_boolean(value), do: true

  defp auto_apply_shape?(%{} = map) do
    Enum.all?(Map.keys(map), &(&1 in @auto_apply_keys)) and
      (not Map.has_key?(map, :from) or is_binary(map.from)) and
      (not Map.has_key?(map, :delay_hours) or
         (is_number(map.delay_hours) and map.delay_hours >= 0))
  end

  defp auto_apply_shape?(_value), do: false

  defp type_error(version, entry, key, valid?, shape) do
    case Map.fetch(entry, key) do
      {:ok, value} ->
        if valid?.(value),
          do: [],
          else: ["declaration #{version}: #{inspect(key)} must be #{shape}"]

      :error ->
        []
    end
  end

  # A minor or major release has to have decided, and so does its release
  # candidate: that is when a missing decision is cheapest to find. "Nothing to do" is written
  # down as `operator_action: []`; silence is not an answer, because every
  # release has an Upgrade notes section and nothing else separates the ones
  # that need the operator from the ones that only inform them.
  defp decision_errors(%Version{patch: 0} = version, entry) do
    version = final(version)

    if is_map(entry) and Map.has_key?(entry, :operator_action),
      do: [],
      else: [
        "#{version} is a minor or major release and #{declarations_path()} has no " <>
          ":operator_action decision for it. Add `\"#{version}\" => %{operator_action: [...]}`, " <>
          "with [] if an operator has nothing to do beyond swapping the image."
      ]
  end

  defp decision_errors(_version, _entry), do: []

  # Every declared action from the first release of the previous minor up to
  # this release, oldest first.
  defp operator_actions(declarations, %Version{} = version) do
    floor = %Version{major: version.major, minor: max(version.minor - 1, 0), patch: 0}
    ceiling = final(version)

    declarations
    |> Enum.flat_map(&actions_within(&1, floor, ceiling))
    |> Enum.sort(fn {a, _}, {b, _} -> Version.compare(a, b) != :gt end)
    |> Enum.map(fn {since, summary} -> %{"since" => to_string(since), "summary" => summary} end)
  end

  defp actions_within({raw, entry}, floor, ceiling) do
    with {:ok, declared} <- Version.parse(raw),
         true <- Version.compare(declared, floor) != :lt,
         true <- Version.compare(declared, ceiling) != :gt do
      for summary <- Map.get(entry, :operator_action, []), do: {declared, String.trim(summary)}
    else
      _ -> []
    end
  end

  ## Rollback and automatic application

  defp rollback_errors(version, %{rollback_to: requirement}) when is_binary(requirement),
    do: requirement_errors(version, :rollback_to, requirement)

  defp rollback_errors(_version, _entry), do: []

  # A range that includes the release itself, or anything newer, is a typo:
  # both fields describe the versions a site is on BEFORE this release.
  defp requirement_errors(version, key, requirement) do
    case Version.parse_requirement(requirement) do
      {:ok, parsed} ->
        if Version.match?(final(version), parsed, allow_pre: false),
          do: [
            "#{version}: #{inspect(key)} #{inspect(requirement)} includes #{version} itself; " <>
              "it names the versions a site runs before this release"
          ],
          else: []

      :error ->
        ["#{version}: #{inspect(key)} #{inspect(requirement)} is not a version requirement"]
    end
  end

  defp auto_apply_errors(_version, entry, _security, _actions)
       when not is_map(entry) or not is_map_key(entry, :auto_apply),
       do: []

  defp auto_apply_errors(_version, %{auto_apply: false}, _security, _actions), do: []

  defp auto_apply_errors(version, %{auto_apply: declared}, security, actions) do
    own_actions = Enum.filter(actions, &(&1["since"] == to_string(final(version))))

    Enum.reject(
      [
        version.pre != [] && "#{version} is a pre-release and cannot declare :auto_apply",
        version.patch == 0 &&
          "#{version} is not a patch release; only a patch may declare :auto_apply",
        not security["fix"] &&
          "#{version} declares :auto_apply but is not a security fix " <>
            "(no `### Security` section, and no `security: true`)",
        own_actions != [] &&
          "#{version} declares :auto_apply and an :operator_action; " <>
            "a release that needs the operator cannot be applied unattended"
      ],
      &(&1 in [false, nil])
    ) ++ from_errors(version, declared)
  end

  defp from_errors(version, %{from: requirement}),
    do: requirement_errors(version, :auto_apply, requirement)

  defp from_errors(_version, _declared), do: []

  defp auto_apply(version, %{auto_apply: declared}, released_at) when declared != false do
    declared = if declared == true, do: %{}, else: declared
    delay_seconds = round(Map.get(declared, :delay_hours, @default_delay_hours) * 3600)

    %{
      "from" => Map.get(declared, :from, patch_line(version)),
      "not_before" => released_at |> DateTime.add(delay_seconds, :second) |> DateTime.to_iso8601()
    }
  end

  defp auto_apply(_version, _entry, _released_at), do: nil

  # Every earlier patch of this release's minor.
  defp patch_line(%Version{major: major, minor: minor} = version),
    do: ">= #{major}.#{minor}.0 and < #{final(version)}"

  # The final release a pre-release leads to; a final version is itself.
  defp final(%Version{} = version), do: %Version{version | pre: []}

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)
end
