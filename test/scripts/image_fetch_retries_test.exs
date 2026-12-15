defmodule KilnCMS.Scripts.ImageFetchRetriesTest do
  @moduledoc """
  The image build's download retries, as build args and as annotations
  (#2805).

  `KILN_FETCH_ATTEMPTS` and `KILN_FETCH_BACKOFF` are `ARG`s of the builder
  stage, with no value, so an unpassed one leaves `retry_download.sh`'s own
  defaults in charge, and the runner stage (the image that ships) never sees
  them. The Dockerfile is read as text and split at its `FROM` lines: a
  `docker build` is too slow for the suite, and this is the shape that
  decides both facts.

  `rel/docker/fetch_warnings.sh` reads a BuildKit plain-progress log and
  prints the wrapper's `::warning::` lines again at the start of a line, where
  GitHub reads them. The image jobs of `ci.yml` and `release.yml` run it.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @script Path.join(@root, "rel/docker/fetch_warnings.sh")
  @shell System.find_executable("dash") || "sh"

  tools = ["sh", "grep", "tr", "sed", "awk"]
  missing = Enum.reject(tools, &System.find_executable/1)
  if missing != [], do: @moduletag(skip: "needs #{Enum.join(missing, ", ")} on PATH")

  # Instructions only: comments may name the variables freely.
  defp instructions(text) do
    text
    |> String.split("\n")
    |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
    |> Enum.join("\n")
  end

  # %{"builder" => text, "runner" => text, ...}, plus :global for what comes
  # before the first FROM.
  defp stages do
    [global | rest] =
      @root
      |> Path.join("Dockerfile")
      |> File.read!()
      |> instructions()
      |> String.split(~r/^(?=FROM\s)/m)

    rest
    |> Map.new(fn stage ->
      [_, name] = Regex.run(~r/\AFROM\s+\S+(?:\s+AS\s+(\S+))?/i, stage) || [nil, nil]
      {name, stage}
    end)
    |> Map.put(:global, global)
  end

  defp annotate(log) do
    path =
      Path.join(System.tmp_dir!(), "fetch-warnings-#{System.unique_integer([:positive])}.log")

    File.write!(path, log)

    try do
      System.cmd(@shell, [@script, path], stderr_to_stdout: true)
    after
      File.rm(path)
    end
  end

  describe "the Dockerfile" do
    test "declares both knobs as valueless ARGs in the builder stage" do
      builder = Map.fetch!(stages(), "builder")

      for name <- ["KILN_FETCH_ATTEMPTS", "KILN_FETCH_BACKOFF"] do
        # No `=default`: an unpassed ARG is unset in a RUN, so the script's
        # defaults (5 attempts, 15 s) stay the only ones.
        assert Regex.match?(~r/^ARG #{name}$/m, builder), "builder has no `ARG #{name}`"
      end
    end

    test "declares them before the first RUN that uses the wrapper" do
      builder = Map.fetch!(stages(), "builder")

      {arg_at, _} = :binary.match(builder, "ARG KILN_FETCH_ATTEMPTS")
      {backoff_at, _} = :binary.match(builder, "ARG KILN_FETCH_BACKOFF")

      [{run_at, _} | _] =
        Regex.scan(~r/^RUN\b[^\n]*(?:\\\n[^\n]*)*retry_download\.sh/m, builder, return: :index)
        |> Enum.map(&hd/1)

      assert arg_at < run_at and backoff_at < run_at
    end

    test "no stage but the builder mentions them, and nothing sets them as ENV" do
      for {name, text} <- stages(), name != "builder" do
        refute text =~ "KILN_FETCH", "#{inspect(name)} names KILN_FETCH_*"
      end

      refute Map.fetch!(stages(), "builder") =~ ~r/^ENV\b[^\n]*KILN_FETCH/m
    end

    test "the runner stage is the last one, so it is the image that ships" do
      dockerfile = instructions(File.read!(Path.join(@root, "Dockerfile")))
      [last | _] = Regex.scan(~r/^FROM\s+\S+(?:\s+AS\s+(\S+))?/im, dockerfile) |> Enum.reverse()
      assert List.last(last) == "runner"
    end
  end

  describe "fetch_warnings.sh" do
    @retry "::warning::retry_download.sh: attempt 1 of 5 failed on a download (exit 1); retrying in 15s: mix deps.compile"
    @gave_up "::warning::retry_download.sh: attempt 5 of 5 failed on a download (exit 1); giving up: mix deps.compile"

    test "re-emits a prefixed warning at the start of a line" do
      log = """
      #23 [builder 14/30] RUN sh /opt/retry_download.sh mix deps.compile
      #23 12.31 ==> vix
      #23 12.40 #{@retry}
      #23 DONE 140.2s
      """

      assert {out, 0} = annotate(log)

      assert out ==
               "::warning title=Image build retried a download::retry_download.sh: " <>
                 "attempt 1 of 5 failed on a download (exit 1); retrying in 15s: mix deps.compile\n"
    end

    test "prints a warning BuildKit's error summary repeats once, in order" do
      log = """
      #23 12.40 #{@retry}
      #23 260.1 #{@gave_up}
      #23 ERROR: process "/bin/sh -c sh /opt/retry_download.sh mix deps.compile" did not complete successfully: exit code: 1
      ------
       > [builder 14/30] RUN sh /opt/retry_download.sh mix deps.compile:
      12.40 #{@retry}
      260.1 #{@gave_up}
      ------
      """

      assert {out, 0} = annotate(log)
      lines = String.split(out, "\n", trim: true)

      assert [first, second] = lines
      assert first =~ "attempt 1 of 5"
      assert second =~ "attempt 5 of 5"

      assert Enum.all?(
               lines,
               &String.starts_with?(&1, "::warning title=Image build retried a download::")
             )
    end

    test "escapes % and drops carriage returns" do
      assert {out, 0} = annotate("#9 1.0 ::warning::retry_download.sh: 100% gone\r\n")

      assert out ==
               "::warning title=Image build retried a download::retry_download.sh: 100%25 gone\n"
    end

    test "prints nothing and exits 0 when no download was retried" do
      assert {"", 0} = annotate("#5 [builder 2/30] RUN mix deps.get\n#5 DONE 3.1s\n")
    end

    test "ignores a ::warning:: that is not the wrapper's" do
      assert {"", 0} = annotate("#5 1.0 ::warning::something else entirely\n")
    end

    test "exits 2 on a log it cannot read" do
      assert {out, 2} =
               System.cmd(@shell, [@script, "/nonexistent/build.log"], stderr_to_stdout: true)

      assert out =~ "cannot read"
    end
  end

  describe "the image workflows" do
    for workflow <- [".github/workflows/ci.yml", ".github/workflows/release.yml"] do
      test "#{workflow} turns the build's retry warnings into annotations" do
        text = File.read!(Path.join(@root, unquote(workflow)))

        assert text =~ "docker buildx history logs"
        assert text =~ "sh rel/docker/fetch_warnings.sh"
        # A failed or timed-out build (a timeout ends as cancelled) is when
        # a giving-up warning matters most.
        assert text =~ ~r/- name: Surface download retries\n\s+if: \$\{\{ always\(\) \}\}/
      end

      test "#{workflow} passes no KILN_FETCH_* build arg" do
        text = File.read!(Path.join(@root, unquote(workflow)))
        refute text =~ ~r/^\s+KILN_FETCH_\w+=/m
      end
    end
  end
end
