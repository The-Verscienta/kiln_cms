defmodule KilnCMS.Scripts.WorkflowPinsTest do
  @moduledoc """
  Two rules every workflow and composite action keeps (#3911), checked here so
  they hold whatever the repository's settings say:

    * a `uses:` names a full commit SHA with the release it is in a comment
      (`actions/checkout@<40 hex> # v7.0.1`), or a path in this repository. A
      tag can be moved to other code after it was reviewed; a commit can't.
      Dependabot bumps the SHA and the comment together.
    * no `${{ }}` inside a `run:`. GitHub pastes the value into the script
      before the shell parses it, so a value with a quote in it becomes shell.
      Pass it through `env:` and quote the variable.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @files Path.wildcard(Path.join(@root, ".github/workflows/*.{yml,yaml}")) ++
           Path.wildcard(Path.join(@root, ".github/actions/**/action.{yml,yaml}"))

  @pinned ~r"^[\w.-]+/[\w.-]+(/[\w./-]+)?@[0-9a-f]{40} # v\d+\.\d+\.\d+$"

  # Every value under `key`, at any depth.
  defp values(%{} = map, key) do
    Enum.flat_map(map, fn
      {^key, value} when is_binary(value) -> [value]
      {_, value} -> values(value, key)
    end)
  end

  defp values(list, key) when is_list(list), do: Enum.flat_map(list, &values(&1, key))
  defp values(_, _), do: []

  # The parser drops comments, so the pin's comment is read from the text.
  defp uses_lines(text) do
    ~r/^\s*(?:- )?uses:\s*(.+?)\s*$/m
    |> Regex.scan(text, capture: :all_but_first)
    |> List.flatten()
  end

  defp unpinned(text) do
    Enum.reject(uses_lines(text), &(String.starts_with?(&1, "./") or &1 =~ @pinned))
  end

  defp interpolated(yaml), do: Enum.filter(values(yaml, "run"), &String.contains?(&1, "${{"))

  test "the scan finds the workflows and the composite action" do
    names = Enum.map(@files, &Path.relative_to(&1, @root))

    assert ".github/workflows/ci.yml" in names
    assert ".github/workflows/release.yml" in names
    assert ".github/actions/setup-mix/action.yml" in names
  end

  for file <- @files do
    @file_path file
    name = Path.relative_to(file, @root)
    @external_resource file

    test "#{name} pins every action to a commit" do
      text = File.read!(@file_path)

      # A `uses:` written some other way (flow style, quoted key) would be
      # missed by the line scan; the parser sees them all.
      assert length(uses_lines(text)) ==
               text |> YamlElixir.read_from_string!() |> values("uses") |> length()

      assert unpinned(text) == []
    end

    test "#{name} expands no expression inside a run script" do
      assert @file_path |> YamlElixir.read_from_file!() |> interpolated() == []
    end
  end

  test "the rules reject what they should" do
    sha = String.duplicate("a1", 20)

    assert unpinned("""
             - uses: actions/checkout@v7
             - uses: actions/checkout@#{sha}
             - uses: actions/checkout@a1a1a1a # v7.0.1
             - uses: docker://alpine:3
             - uses: actions/cache/save@#{sha} # v6.1.0
             - uses: ./.github/actions/setup-mix
           """) == [
             "actions/checkout@v7",
             "actions/checkout@#{sha}",
             "actions/checkout@a1a1a1a # v7.0.1",
             "docker://alpine:3"
           ]

    assert [_] =
             "jobs: {a: {steps: [{run: 'echo ${{ github.ref_name }}'}, {run: 'echo $REF'}]}}"
             |> YamlElixir.read_from_string!()
             |> interpolated()
  end
end
