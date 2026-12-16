defmodule KilnCMS.Scripts.BackupOverlayTest do
  @moduledoc """
  `rel/overlays/bin/backup` (#2234): the release's backup command line. It
  must route each command to `eval` or `rpc`, never put what the operator
  typed inside the Elixir expression, refuse an argument holding a line
  break, and pass the exit status through.

  The release binary is a stub `kiln_cms` beside a copy of the script, which
  records its mode and expression and exits with `$STUB_EXIT`. Runs under
  dash where it is installed (the runner image's `/bin/sh`), else `sh`.

  `async: false`: it spawns processes; nothing global is touched, but the
  stub's files share the tmp namespace with the other script tests.
  """
  use ExUnit.Case, async: false

  @script Path.expand("../../rel/overlays/bin/backup", __DIR__)
  @shell System.find_executable("dash") || "sh"

  tools = ["sh", "base64", "tr"]
  missing = Enum.reject(tools, &System.find_executable/1)
  if missing != [], do: @moduletag(skip: "needs #{Enum.join(missing, ", ")} on PATH")

  # Where a real core file can be kept in the test's own directory: Linux,
  # with a plain file name as its core pattern. Anywhere else it would be
  # written to a system directory or handed to a crash reporter.
  core_skip =
    case {:os.type(), File.read("/proc/sys/kernel/core_pattern")} do
      {{:unix, :linux}, {:ok, pattern}} ->
        if pattern =~ ~r/\A[^|\/]+\z/,
          do: nil,
          else: "this host's core_pattern doesn't write to the working directory"

      {os, _pattern} ->
        "a core file can't be kept in the test's directory on #{inspect(os)}"
    end

  if core_skip, do: IO.puts(:stderr, "note: skipping the real core file test: " <> core_skip)
  @core_skip core_skip

  @expr ~r/\AKilnCMS\.Release\.backup\("([A-Za-z0-9+\/=]*)"\)\z/

  setup do
    tmp =
      Path.join(System.tmp_dir!(), "kiln_backup_overlay_#{System.unique_integer([:positive])}")

    bin = Path.join(tmp, "bin")
    File.mkdir_p!(bin)
    on_exit(fn -> File.rm_rf!(tmp) end)

    File.cp!(@script, Path.join(bin, "backup"))

    stub = Path.join(bin, "kiln_cms")

    File.write!(stub, """
    #!/bin/sh
    dir="$(dirname "$0")"
    echo call >> "$dir/calls"
    printf '%s' "$1" > "$dir/mode"
    printf '%s' "$2" > "$dir/expr"
    printf '%s %s' "$(ulimit -Sc)" "$(ulimit -Hc)" > "$dir/core"
    if [ -n "${STUB_CRASH:-}" ]; then marker=$STUB_CRASH; kill -ABRT $$; fi
    exit "${STUB_EXIT:-0}"
    """)

    File.chmod!(stub, 0o755)
    %{tmp: tmp, bin: bin}
  end

  defp backup(ctx, args, stub_exit \\ "0") do
    System.cmd(@shell, [Path.join(ctx.bin, "backup") | args],
      cd: ctx.tmp,
      env: [{"STUB_EXIT", stub_exit}],
      stderr_to_stdout: true
    )
  end

  # As `backup/2`, with the core file limit raised first as far as it goes, so
  # a limit of 0 can only be the script's. `before` is shell code to run first
  # in the script's own shell.
  defp backup_with_cores(ctx, args, opts \\ []) do
    code =
      ~s|ulimit -Sc "$(ulimit -Hc)" \|\| exit 99; | <>
        Keyword.get(opts, :before, "") <> ~s|. "$0"|

    System.cmd(@shell, ["-c", code, Path.join(ctx.bin, "backup") | args],
      cd: ctx.tmp,
      env: Keyword.get(opts, :env, []),
      stderr_to_stdout: true
    )
  end

  defp core_limits(ctx), do: ctx.bin |> Path.join("core") |> File.read!() |> String.split(" ")

  defp calls(ctx) do
    case File.read(Path.join(ctx.bin, "calls")) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, :enoent} -> 0
    end
  end

  defp mode(ctx), do: File.read!(Path.join(ctx.bin, "mode"))

  # The argv the release would decode from the recorded expression.
  defp decoded(ctx) do
    expr = File.read!(Path.join(ctx.bin, "expr"))
    assert [_, encoded] = Regex.run(@expr, expr), "not a bare base64 literal: #{expr}"
    assert {:ok, argv} = KilnCMS.Release.decode_backup_argv(encoded)
    argv
  end

  test "run, rescan and prune go through rpc, one call each", ctx do
    for command <- ~w(run rescan prune) do
      File.rm(Path.join(ctx.bin, "calls"))
      assert {_out, 0} = backup(ctx, [command, "--json"])
      assert calls(ctx) == 1
      assert mode(ctx) == "rpc"
      assert decoded(ctx) == [command, "--json"]
    end
  end

  test "list, verify, preflight, help, no arguments and an unknown command go through eval",
       ctx do
    for args <- [
          ["list"],
          ["verify", "x"],
          ["preflight", "x", "--components", "db", "--json"],
          ["help"],
          [],
          ["bogus"],
          ["--json", "run"]
        ] do
      File.rm(Path.join(ctx.bin, "calls"))
      assert {_out, 0} = backup(ctx, args)
      assert calls(ctx) == 1
      assert mode(ctx) == "eval"
      assert decoded(ctx) == args
    end
  end

  describe "core files" do
    test "are off for preflight and verify, for good, and left as they were for every other " <>
           "command",
         ctx do
      {hard, 0} = System.cmd(@shell, ["-c", "ulimit -Hc"])
      hard = String.trim(hard)
      assert hard != "0", "this shell can't have core files, so nothing here can be told apart"

      # verify decrypts a backup with a key (#3824): the key and the plaintext
      # are in memory too.
      for args <- [
            ["preflight", "x"],
            ["preflight"],
            ["preflight", "x", "--json"],
            ["verify", "x"],
            ["verify", "x", "--identity-file", "/k", "--json"],
            ["verify", "preflight"]
          ] do
        assert {_out, 0} = backup_with_cores(ctx, args)
        assert core_limits(ctx) == ["0", "0"], inspect(args)
        assert mode(ctx) == "eval"
        assert decoded(ctx) == args
      end

      for args <- [
            ["list"],
            ["help"],
            [],
            ["bogus"],
            ["--json", "preflight"],
            ["run"],
            ["rescan"],
            ["prune"]
          ] do
        assert {_out, 0} = backup_with_cores(ctx, args)
        assert core_limits(ctx) == [hard, hard], inspect(args)
      end
    end

    test "that can't be turned off stop preflight and verify, and no other command", ctx do
      for before <- [
            # Refused outright.
            "ulimit() { return 1; }; ",
            # Claims to work, but the limit is still on.
            ~s|ulimit() { [ "$1" = -c ] \|\| echo unlimited; }; |,
            # Only one of the two limits is off.
            ~s|ulimit() { case $1 in -Sc) echo 0 ;; -Hc) echo unlimited ;; esac; }; |,
            ~s|ulimit() { case $1 in -Hc) echo 0 ;; -Sc) echo 1024 ;; esac; }; |
          ] do
        File.rm(Path.join(ctx.bin, "calls"))

        for command <- ["preflight", "verify"] do
          assert {out, 1} = backup_with_cores(ctx, [command, "x"], before: before)
          assert out =~ "couldn't turn off core files, so #{command} read nothing"
        end

        assert calls(ctx) == 0, before

        for args <- [["list"], ["help"], ["run"]] do
          assert {_out, 0} = backup_with_cores(ctx, args, before: before)
        end

        assert calls(ctx) == 3
      end
    end

    test "that can't be turned off give the CLI's own JSON failure on stdout with --json " <>
           "(#3561)",
         ctx do
      for command <- ["preflight", "verify"],
          before <- [
            "ulimit() { return 1; }; ",
            ~s|ulimit() { [ "$1" = -c ] \|\| echo unlimited; }; |
          ],
          args <- [[command, "20261118-031700", "--json"], [command, "--json", "20261118-031700"]] do
        message = "couldn't turn off core files, so #{command} read nothing"
        {1, expected} = KilnCMS.Backups.CLI.failure(args, "core_limit", message)
        File.rm(Path.join(ctx.bin, "calls"))
        # Output is stdout and stderr together: one JSON line and nothing else.
        # Key order is the encoder's own, so the objects are compared.
        assert {out, 1} = backup_with_cores(ctx, args, before: before)
        assert [_line] = String.split(out, "\n", trim: true)
        assert String.ends_with?(out, "\n")
        assert Jason.decode!(out) == Jason.decode!(expected), inspect({before, args})

        assert %{
                 "schema" => 1,
                 "command" => ^command,
                 "ok" => false,
                 "exit_code" => 1,
                 "error" => %{"code" => "core_limit", "message" => ^message}
               } = Jason.decode!(out)

        assert calls(ctx) == 0
      end
    end

    @tag skip: @core_skip || false
    test "a real crash leaves none with the limit, and one without it", ctx do
      marker = "COREMARK" <> Base.encode16(:crypto.strong_rand_bytes(9))
      env = [{"STUB_CRASH", marker}]

      cores = fn -> ctx.bin |> Path.join("*") |> Path.wildcard() |> Enum.filter(&core?/1) end

      {_out, status} = backup_with_cores(ctx, ["preflight", "x"], env: env)
      assert status != 0
      assert cores.() == []

      # The control, without the limit: the stand-in's core file holds the marker.
      {_out, status} = backup_with_cores(ctx, ["list"], env: env)
      assert status != 0
      assert [core | _] = cores.()
      assert File.read!(core) =~ marker
    end

    defp core?(path), do: match?({:ok, <<0x7F, "ELF", _rest::binary>>}, File.read(path))
  end

  test "the script's own comment names every command" do
    comment = @script |> File.read!() |> String.split("set -eu") |> hd()
    for command <- ~w(list verify preflight help run rescan prune), do: assert(comment =~ command)
  end

  test "nothing typed reaches the expression; every argument round-trips", ctx do
    args = [
      "verify",
      "it's",
      "a b",
      "$(touch pwned)",
      "`touch pwned2`",
      "\#{System.halt()}",
      "\"); System.halt(); (\"",
      "\\",
      "",
      "--json",
      "é"
    ]

    assert {_out, 0} = backup(ctx, args)
    assert decoded(ctx) == args

    for dir <- [ctx.tmp, ctx.bin], name <- ["pwned", "pwned2"] do
      refute File.exists?(Path.join(dir, name))
    end
  end

  test "an argument with a line break exits 2 and calls nothing", ctx do
    assert {out, 2} = backup(ctx, ["verify", "a\nb"])
    assert out =~ "holds a line break"
    assert calls(ctx) == 0
  end

  test "the release's exit status passes through", ctx do
    for status <- ["0", "1", "2"] do
      assert {_out, code} = backup(ctx, ["list"], status)
      assert Integer.to_string(code) == status

      assert {_out, code} = backup(ctx, ["run"], status)
      assert Integer.to_string(code) == status
    end
  end

  test "the script parses and is executable" do
    assert {_out, 0} = System.cmd(@shell, ["-n", @script])

    case System.cmd("git", ["ls-files", "-s", @script], stderr_to_stdout: true) do
      {"100755 " <> _, 0} -> :ok
      {"", 0} -> assert Bitwise.band(File.stat!(@script).mode, 0o111) != 0
      {other, _} -> flunk("unexpected git mode: #{other}")
    end
  end
end
