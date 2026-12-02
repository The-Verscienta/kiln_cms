defmodule KilnCMS.Backups.Restore.ReaderTest do
  @moduledoc """
  `KilnCMS.Backups.Restore.Reader` (part of #2226): a child's standard output,
  up to a byte, line and time limit, with its errors discarded, its
  environment cleared and its file size limited to 0.

  `async: false`: it sets environment variables, which are VM-wide.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.Restore.{Bounded, Reader}
  alias KilnCMS.Test.{Eventually, OsProcess}

  @sh System.find_executable("sh")
  @limits [max_bytes: 10_000, max_lines: 1_000, timeout: 10_000]

  defp read(script, opts \\ []),
    do: Reader.read(@sh, ["-c", script], Keyword.merge(@limits, opts))

  test "returns the output of a command that exits 0" do
    assert read("printf 'a\\nb\\n'") == {:ok, "a\nb\n"}
  end

  test "a failed command's output is dropped, not returned" do
    assert read("echo ROWMARKER; exit 3") == {:error, :command_failed}
    assert read("echo ROWMARKER; kill -9 $$") == {:error, :command_failed}
    assert Reader.read("/nonexistent/pg_restore", [], @limits) == {:error, :command_failed}
  end

  test "standard error never joins the output" do
    assert read("printf one; echo ROWMARKER >&2; printf two") == {:ok, "onetwo"}
  end

  test "stops a command at the byte limit" do
    # No time limit could be what stopped it: the limit is minutes away.
    started = System.monotonic_time(:millisecond)

    assert read("while :; do printf 'xxxxxxxxxxxxxxxxxxxxxxxxxxxxxxxx'; done",
             max_lines: 1_000_000,
             timeout: 120_000
           ) == {:error, :byte_limit}

    assert System.monotonic_time(:millisecond) - started < 60_000
  end

  test "output of exactly the byte limit passes, and one byte more doesn't" do
    assert {:ok, out} = read("head -c 10000 /dev/zero")
    assert byte_size(out) == 10_000
    assert read("head -c 10001 /dev/zero") == {:error, :byte_limit}
  end

  test "stops a command at the line limit" do
    assert read("while :; do echo; done", max_bytes: 100_000_000, timeout: 120_000) ==
             {:error, :line_limit}
  end

  # Ends by itself, so without the limit it would pass, not time out.
  test "exactly the line limit passes, and one line more doesn't" do
    assert {:ok, _} = read("i=0; while [ $i -lt 1000 ]; do echo; i=$((i+1)); done")
    assert read("i=0; while [ $i -le 1000 ]; do echo; i=$((i+1)); done") == {:error, :line_limit}
  end

  test "stops a silent command, and a chatty one, at the deadline" do
    assert read("sleep 30", timeout: 200) == {:error, :timeout}
    assert read("while :; do echo x; sleep 0.05; done", timeout: 400) == {:error, :timeout}
  end

  @tag :tmp_dir
  test "a stopped command leaves no process and no message", %{tmp_dir: dir} do
    for {name, script, opts} <- [
          {"bytes", "while :; do printf xxxxxxxxxxxxxxxx; done", [timeout: 120_000]},
          {"lines", "while :; do echo; done", [max_bytes: 100_000_000, timeout: 120_000]},
          {"time", "sleep 30", [timeout: 1_000]}
        ] do
      # The child has no file to record its pid in, so it is found by its argument.
      tag = "kiln-reader-#{name}-#{System.unique_integer([:positive])}"
      _ = dir

      assert {:error, _limit} =
               Reader.read(@sh, ["-c", script, tag], Keyword.merge(@limits, opts))

      assert_no_process(tag)
    end

    assert Process.info(self(), :messages) == {:messages, []}
  end

  # The reader is paused until three messages are waiting. The first is over
  # the limit, so the other two are left unless they're dropped.
  @tag :tmp_dir
  test "output that was already waiting is dropped too", %{tmp_dir: dir} do
    go = Path.join(dir, "go")
    test = self()

    reader =
      spawn(fn ->
        result =
          Reader.read(
            @sh,
            [
              "-c",
              "while [ ! -e \"$1\" ]; do sleep 0.05; done; " <>
                "for x in a b c; do printf $x; sleep 0.3; done; sleep 20",
              "sh",
              go
            ],
            max_bytes: 0,
            max_lines: 10,
            timeout: 60_000
          )

        send(test, {:read, result, Process.info(self(), :messages)})
      end)

    Eventually.eventually(fn ->
      match?({:links, links} when links != [], Process.info(reader, :links))
    end)

    true = :erlang.suspend_process(reader)
    File.touch!(go)

    Eventually.eventually(
      fn -> elem(Process.info(reader, :message_queue_len), 1) >= 3 end,
      timeout_ms: 10_000
    )

    true = :erlang.resume_process(reader)
    assert_receive {:read, {:error, :byte_limit}, {:messages, []}}, 5_000
  end

  test "a killed caller takes the command with it" do
    tag = "kiln-reader-killed-#{System.unique_integer([:positive])}"

    caller =
      spawn(fn ->
        Bounded.run(
          fn ->
            Reader.read(@sh, ["-c", "sleep 30; :", tag], Keyword.put(@limits, :timeout, 60_000))
          end,
          60_000
        )
      end)

    Eventually.eventually(fn -> processes(tag) != [] end, timeout_ms: 10_000)
    Process.exit(caller, :kill)
    assert_no_process(tag)
  end

  describe "the command's environment" do
    test "holds no secret, connection setting or other variable of ours" do
      names =
        ~w(SECRET_KEY_BASE PREVIOUS_SECRET_KEY_BASE TOKEN_SIGNING_SECRET DATABASE_URL
           BACKUP_DATABASE_URL PGHOST PGPASSWORD PGSERVICEFILE PGMADEUP KILN_MADE_UP_SECRET)

      before = Map.new(names, &{&1, System.get_env(&1)})

      on_exit(fn ->
        for {name, value} <- before,
            do: if(value, do: System.put_env(name, value), else: System.delete_env(name))
      end)

      for name <- names, do: System.put_env(name, "ENVMARKER")

      assert {:ok, env} = Reader.read("/usr/bin/env", [], @limits)
      refute env =~ "ENVMARKER"
      for name <- names, do: refute(env =~ name <> "=")
      assert env =~ "LC_ALL=C\n"
      assert env =~ "TMPDIR=/dev/null\n"
    end
  end

  describe "files" do
    @tag :tmp_dir
    test "no data is written to one; an empty one can still be created", %{tmp_dir: dir} do
      existing = Path.join(dir, "existing")
      File.write!(existing, "kept")
      created = Path.join(dir, "created")

      for path <- [existing, created] do
        assert {:error, :command_failed} =
                 Reader.read(@sh, ["-c", "/bin/echo changed >> \"$1\"", "sh", path], @limits)
      end

      assert File.read!(existing) == "kept"
      # An empty file can still be created: the limit is on what is written.
      assert File.read(created) in [{:ok, ""}, {:error, :enoent}]
    end

    test "nor leave a core file, nor start in our directory" do
      assert read("ulimit -Sc; ulimit -Sf; pwd") == {:ok, "0\n0\n/\n"}
      # Nor can it raise either limit again. The soft core limit is often
      # already 0, so only this shows that the reader set it.
      assert read("ulimit -Hc; ulimit -Hf") == {:ok, "0\n0\n"}
    end
  end

  test "a bare program name is refused" do
    assert_raise ArgumentError, ~r/absolute/, fn -> Reader.read("kill", ["-0", "1"], @limits) end
  end

  defp assert_no_process(tag) do
    Eventually.eventually(fn -> processes(tag) == [] end,
      timeout_ms: 10_000,
      message: fn -> "still running: #{inspect(processes(tag))}" end
    )
  end

  # The pids whose command line holds `tag`, zombies left out.
  defp processes(tag) do
    {out, 0} = System.cmd("ps", ["-axo", "pid=,command="])

    for line <- String.split(out, "\n", trim: true),
        String.contains?(line, tag),
        [pid | _] = String.split(line),
        not OsProcess.gone?(pid),
        do: pid
  end
end
