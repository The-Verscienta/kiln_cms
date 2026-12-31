defmodule KilnCMS.Scripts.UpgradePolicyOverlayTest do
  @moduledoc """
  `rel/overlays/bin/upgrade-policy` (ADR 0121): the script an updater runs
  from the image a site already runs, with no environment at all.

  It must start the release's own `erl` and never `bin/kiln_cms eval`, which
  evaluates `config/runtime.exs` and so needs the site's secrets. Its
  standard output must be the answer alone, so the VM's own standard output
  goes to standard error and the answer travels on a descriptor of its own
  (the image build asserts that against the real release, where the VM does
  print a warning at boot). The test
  stands a release up from this toolchain: this VM's ERTS and `start_clean`
  boot script, and symlinks to the compiled `elixir`, `jason` and `kiln_cms`
  where a release has its `lib/`. The image build runs the same command
  against the real release (`Dockerfile`).

  Each release has a private working directory for the child VM.
  """
  use ExUnit.Case, async: true

  @script Path.expand("../../rel/overlays/bin/upgrade-policy", __DIR__)
  @selftest Path.expand("../../rel/overlays/share/upgrade-policy/selftest.json", __DIR__)

  root = List.to_string(:code.root_dir())
  erts = Path.join(root, "erts-#{:erlang.system_info(:version)}")
  boot = Path.join(root, "bin/start_clean.boot")

  missing =
    Enum.reject(["sh", "env"], &System.find_executable/1) ++
      Enum.reject([Path.join(erts, "bin/erl"), boot], &File.exists?/1)

  if missing != [], do: @moduletag(skip: "needs #{Enum.join(missing, ", ")}")

  @erts erts
  @boot boot

  setup do
    release =
      Path.join(
        System.tmp_dir!(),
        "kiln_upgrade_policy_#{System.pid()}_#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf!(release) end)

    for dir <- ["bin", "lib", "releases/0.0.0", "work"],
        do: File.mkdir_p!(Path.join(release, dir))

    File.ln_s!(@erts, Path.join(release, Path.basename(@erts)))
    File.cp!(@boot, Path.join(release, "releases/0.0.0/start_clean.boot"))

    for app <- [:elixir, :jason, :kiln_cms] do
      File.ln_s!(List.to_string(:code.lib_dir(app)), Path.join(release, "lib/#{app}-0.0.0"))
    end

    script = Path.join(release, "bin/upgrade-policy")
    File.cp!(@script, script)
    File.chmod!(script, 0o755)

    %{release: release, script: script}
  end

  # Runs the script with an empty environment and `input` on standard input,
  # from a directory that is not the release, and returns
  # `{exit_code, stdout, stderr}`.
  defp run(ctx, args, input, env \\ []) do
    input_file = Path.join(ctx.release, "input.json")
    stderr_file = Path.join(ctx.release, "stderr")
    File.write!(input_file, input)

    assignments = Enum.map(env, fn {name, value} -> "#{name}=#{value}" end)

    {stdout, code} =
      System.cmd(
        "sh",
        ["-c", ~s(exec env -i "$@" < "$INPUT" 2> "$STDERR"), "sh"] ++
          assignments ++ [ctx.script | args],
        env: [{"INPUT", input_file}, {"STDERR", stderr_file}],
        cd: Path.join(ctx.release, "work")
      )

    {code, stdout, File.read!(stderr_file)}
  end

  test "the script is executable and never goes through the release's eval" do
    assert Bitwise.band(File.stat!(@script).mode, 0o111) == 0o111

    code =
      @script
      |> File.read!()
      |> String.split("\n")
      |> Enum.reject(&String.starts_with?(String.trim_leading(&1), "#"))
      |> Enum.join("\n")

    refute code =~ "kiln_cms"
    refute code =~ "eval K"
    assert code =~ "ERL_CRASH_DUMP_SECONDS=0"
    assert code =~ "env -i"
  end

  test "with an empty environment it applies the checked-in input: exit 0, one object", ctx do
    assert {0, stdout, ""} = run(ctx, ["decide"], File.read!(@selftest))

    assert [line] = String.split(stdout, "\n", trim: true)
    assert String.ends_with?(stdout, "\n")

    assert %{"decision" => "apply", "from_version" => "1.19.0", "to_version" => "1.19.1"} =
             Jason.decode!(line)
  end

  test "a refusal is exit 3 and a wait is exit 4", ctx do
    input = @selftest |> File.read!() |> Jason.decode!()

    assert {3, stdout, ""} =
             run(ctx, ["decide"], Jason.encode!(%{input | "target_version" => "9.9.9"}))

    assert %{"decision" => "refuse", "reason" => "target_mismatch"} = Jason.decode!(stdout)

    waiting = %{input | "trigger" => "automatic", "now" => "2027-01-06T15:00:00Z"}
    assert {4, stdout, ""} = run(ctx, ["decide"], Jason.encode!(waiting))
    assert %{"decision" => "wait", "retry_at" => "2027-01-06T20:00:00Z"} = Jason.decode!(stdout)
  end

  test "reach answers on exit 0", ctx do
    input = @selftest |> File.read!() |> Jason.decode!()

    reach =
      input |> Map.take(["version", "settings", "running"]) |> Map.put("candidates", ["1.19.4"])

    assert {0, stdout, ""} = run(ctx, ["reach"], Jason.encode!(reach))
    assert %{"running_version" => "1.19.0", "patch" => "1.19.4"} = Jason.decode!(stdout)
  end

  test "unusable input and an unknown command are exit 2, still with one object", ctx do
    for {args, input, error} <- [
          {["decide"], "{", "invalid_json"},
          {["decide"], "", "invalid_json"},
          {["decide"], ~s({"version": 7}), "unsupported_version"},
          {["verify"], "{}", "unknown_command"},
          {[], "{}", "unknown_command"}
        ] do
      assert {2, stdout, ""} = run(ctx, args, input)
      assert [line] = String.split(stdout, "\n", trim: true)
      assert %{"error" => ^error, "version" => 1, "policy_level" => 1} = Jason.decode!(line)
    end
  end

  test "an answer larger than a pipe's buffer arrives whole", ctx do
    %{attestations: most} = Kiln.Release.UpgradePolicy.limits()
    input = @selftest |> File.read!() |> Jason.decode!()
    junk = List.duplicate(%{"predicate" => %{}, "certificate" => "not a certificate"}, most - 1)

    input =
      input
      |> update_in(["running", "attestations"], &(&1 ++ junk))
      |> update_in(["candidate", "attestations"], &(&1 ++ junk))
      |> put_in(["candidate", "withdrawals"], junk)

    assert {0, stdout, ""} = run(ctx, ["decide"], Jason.encode!(input))
    assert byte_size(stdout) > 200_000
    assert %{"decision" => "apply", "ignored" => ignored} = Jason.decode!(stdout)
    assert length(ignored) == 3 * (most - 1)
  end

  test "text that is not ASCII arrives as it was sent, with no locale at all", ctx do
    import Kiln.Release.Fixtures

    summary = "Set NEW_SECRET — see the notes… café 日本"

    candidate =
      "1.20.0"
      |> attested()
      |> put_in(["predicate", "operator_action"], [%{"since" => "1.20.0", "summary" => summary}])

    input = decide_input(attested("1.19.0"), candidate)

    # As JSON escapes and as raw UTF-8: an updater may send either.
    for text <- [Jason.encode!(input), Jason.encode!(input, escape: :unicode_safe)] do
      assert {0, stdout, ""} = run(ctx, ["decide"], text)
      assert String.valid?(stdout)

      assert %{"decision" => "apply", "operator_actions" => [%{"summary" => ^summary}]} =
               Jason.decode!(stdout)
    end

    assert Jason.encode!(input) =~ "日本"
    refute Jason.encode!(input, escape: :unicode_safe) =~ "日本"
  end

  test "more input than the limit is exit 2, and is not read to its end", ctx do
    most = Kiln.Release.UpgradePolicy.CLI.max_input_bytes()
    selftest = File.read!(@selftest)

    assert {0, _stdout, ""} = run(ctx, ["decide"], String.pad_trailing(selftest, most))

    assert {2, stdout, ""} = run(ctx, ["decide"], String.pad_trailing(selftest, 3 * most))
    assert %{"error" => "input_too_large"} = Jason.decode!(stdout)
  end

  test "an answer that cannot be written is exit 70, never exit 0 with nothing", ctx do
    # The reader of standard output is gone before the VM has started.
    input_file = Path.join(ctx.release, "input.json")
    File.write!(input_file, File.read!(@selftest))

    # `sh` has no way to ask for the first command's status, so it is
    # written to a file by a subshell.
    wrapper = """
    { "$1" decide < "$2" 2> "$3"; echo $? > "$4"; } | :
    """

    stderr_file = Path.join(ctx.release, "stderr")
    status_file = Path.join(ctx.release, "status")

    {_output, 0} =
      System.cmd(
        "sh",
        ["-c", wrapper, "sh", ctx.script, input_file, stderr_file, status_file],
        cd: Path.join(ctx.release, "work")
      )

    assert String.trim(File.read!(status_file)) == "70"
    assert File.read!(stderr_file) =~ "the answer could not be written"
  end

  test "the server's Erlang flags in the environment do not reach this VM", ctx do
    # A node name would start distribution, which needs a cookie file and a
    # port; a bad flag would stop the VM before it read anything.
    env = [{"ERL_FLAGS", "-sname kiln -not_a_flag"}, {"ERL_AFLAGS", "-name kiln@nowhere.invalid"}]
    assert {0, stdout, ""} = run(ctx, ["decide"], File.read!(@selftest), env)
    assert %{"decision" => "apply"} = Jason.decode!(stdout)
  end

  test "it writes nothing beside itself", ctx do
    before = ctx.release |> File.ls!() |> Enum.sort()
    assert {2, _stdout, ""} = run(ctx, ["decide"], "{")
    # The harness's own two files, and nothing of the VM's: no crash dump.
    assert Enum.sort(File.ls!(ctx.release)) -- before == ["input.json", "stderr"]
    refute File.exists?(Path.join(ctx.release, "work/erl_crash.dump"))
  end

  test "with standard output closed it exits as a crash, not as unusable input", ctx do
    {_output, code} =
      System.cmd("sh", ["-c", ~s(exec "$0" decide < /dev/null >&- 2> /dev/null), ctx.script])

    assert code == 70
  end

  test "a release it cannot enter is a crash as well, not the shell's own 2", ctx do
    # The script's text run under a name whose directory does not exist.
    {output, code} =
      System.cmd(
        "sh",
        ["-c", File.read!(ctx.script), "/nonexistent/kiln/bin/upgrade-policy", "decide"],
        stderr_to_stdout: true
      )

    assert code == 70
    assert output =~ "cannot enter the release"
  end

  test "outside a release it says so on standard error and exits as a crash", ctx do
    File.rm_rf!(Path.join(ctx.release, "releases"))
    assert {70, "", stderr} = run(ctx, ["decide"], "{}")
    assert stderr =~ "not a Kiln release"
  end
end
