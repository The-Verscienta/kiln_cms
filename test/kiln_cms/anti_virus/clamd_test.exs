defmodule KilnCMS.AntiVirus.ClamdTest do
  @moduledoc """
  The `clamd` client (part of #2263) against `KilnCMS.FakeClamd`: one answer is
  clean, and everything else that can happen to a scan refuses the file.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.AntiVirus.Clamd
  alias KilnCMS.FakeClamd

  @moduletag :tmp_dir

  defp file(%{tmp_dir: dir}, bytes) do
    path = Path.join(dir, "upload")
    File.write!(path, bytes)
    path
  end

  defp deadline(ms), do: System.monotonic_time(:millisecond) + ms

  defp scan(context, opts, extra \\ []) do
    path = file(context, extra[:bytes] || "hello, world")
    clamd = FakeClamd.start(extra[:transport] || :tcp, opts)
    Clamd.scan(path, clamd.config, deadline(extra[:ms] || 5_000))
  end

  defp timed(fun) do
    {micros, result} = :timer.tc(fun)
    {div(micros, 1000), result}
  end

  for transport <- [:tcp, :socket] do
    describe "over #{transport}" do
      @describetag transport: transport

      test "exactly `stream: OK` is clean", %{transport: transport} = context do
        assert scan(context, [reply: "stream: OK\0"], transport: transport) == :clean
        assert_receive {:clamd, :stream, "hello, world", [12]}
      end

      test "FOUND is infected, with the signature's name", %{transport: transport} = context do
        assert scan(context, [reply: "stream: Win.Test.EICAR_HDB-1 FOUND\0"],
                 transport: transport
               ) == {:infected, "Win.Test.EICAR_HDB-1"}
      end

      test "a large file arrives whole, in chunks", %{transport: transport} = context do
        bytes = :crypto.strong_rand_bytes(5_000_000)

        assert scan(context, [reply: "stream: OK\0"], transport: transport, bytes: bytes) ==
                 :clean

        assert_receive {:clamd, :stream, ^bytes, sizes}
        assert Enum.max(sizes) == 64 * 1024
        assert Enum.sum(sizes) == 5_000_000
      end

      test "an answer that comes too late is a timeout", %{transport: transport} = context do
        silent = fn _socket -> Process.sleep(:infinity) end

        {ms, result} =
          timed(fn -> scan(context, [reply: silent], transport: transport, ms: 200) end)

        assert result == {:error, :timeout}
        assert ms < 2_000
      end

      test "a peer that stops reading holds nothing past the deadline",
           %{transport: transport} = context do
        stuck = [on_accept: fn _socket -> Process.sleep(:infinity) end]
        bytes = :binary.copy("x", 20_000_000)

        {ms, result} =
          timed(fn -> scan(context, stuck, transport: transport, ms: 300, bytes: bytes) end)

        assert result == {:error, :timeout}
        # Closing a socket with unsent bytes waits 5 seconds or more by default.
        assert ms < 3_000
      end
    end
  end

  describe "nothing but the one clean answer lets a file through" do
    for {name, reply, expected} <- [
          {"an ERROR", "stream: Can't allocate memory ERROR\0", {:error, :scanner_error}},
          {"the size limit", "INSTREAM size limit exceeded. ERROR\0", {:error, :size_limit}},
          {"a scan limit", "stream: Heuristics.Limits.Exceeded.MaxFiles FOUND\0",
           {:error, :limits_exceeded}},
          {"an old scan limit", "stream: Heuristics.Limits.Exceeded FOUND\0",
           {:error, :limits_exceeded}},
          {"garbage", <<0xFF, 0xFE, 1, 2, 0>>, {:error, :unexpected_reply}},
          {"an HTTP server", "HTTP/1.1 200 OK\r\n\r\n", {:error, :unexpected_reply}},
          {"an empty reply", "\0", {:error, :unexpected_reply}},
          {"no reply", "", {:error, :connection_lost}},
          {"an OK cut before its end", "stream: OK", {:error, :unexpected_reply}},
          {"a FOUND cut before its end", "stream: Eicar FOUND", {:error, :unexpected_reply}},
          {"an OK with more after it", "stream: OK\0stream: Eicar FOUND\0",
           {:error, :unexpected_reply}},
          {"another stream's OK", "/tmp/x: OK\0", {:error, :unexpected_reply}},
          {"an OK in other letters", "stream: ok\0", {:error, :unexpected_reply}},
          {"an OK with a space", "stream: OK \0", {:error, :unexpected_reply}},
          {"an OK on a line", "stream: OK\n\0", {:error, :unexpected_reply}},
          {"an unknown command", "UNKNOWN COMMAND\0", {:error, :unexpected_reply}},
          {"a reply over 4 KB", String.duplicate("a", 5_000) <> "\0", {:error, :unexpected_reply}}
        ] do
      @reply reply
      @expected expected
      test name, context do
        assert scan(context, reply: @reply) == @expected
      end
    end

    test "an answer in pieces is put together", context do
      reply = fn socket ->
        for piece <- ["stre", "am: O", "K", "\0"] do
          :gen_tcp.send(socket, piece)
          Process.sleep(20)
        end
      end

      assert scan(context, reply: reply) == :clean
    end

    test "an answer one byte at a time cannot outlast the deadline", context do
      drip = fn socket ->
        Enum.find(1..1_000, fn _n ->
          Process.sleep(50)
          :gen_tcp.send(socket, "a") != :ok
        end)
      end

      {ms, result} = timed(fn -> scan(context, [reply: drip], ms: 300) end)
      assert result == {:error, :timeout}
      assert ms < 2_000
    end

    test "a signature's name is safe to log", context do
      name = "Evil\e[31m\r\nfake log line" <> String.duplicate("n", 500)

      assert {:infected, "Evil[31mfake log line" <> rest} =
               scan(context, reply: "stream: #{name} FOUND\0")

      assert String.length(rest) < 200
      assert {:infected, _name} = scan(context, reply: <<"stream: ", 0xFF, " FOUND", 0>>)
    end
  end

  describe "an answer before the whole file is sent" do
    # Bigger than the socket's buffers, so the client is still sending.
    @big :binary.copy("x", 20_000_000)

    defp early(context, reply) do
      early = fn socket ->
        :gen_tcp.send(socket, reply)
        # Keep reading, as `clamd` does not: the client must stop by itself.
        Stream.repeatedly(fn -> :gen_tcp.recv(socket, 0) end)
        |> Enum.find(&match?({:error, _closed}, &1))
      end

      scan(context, [early: early], bytes: @big)
    end

    test "an OK is not about the whole file", context do
      assert early(context, "stream: OK\0") == {:error, :unexpected_reply}
    end

    test "the size limit is told as such", context do
      assert early(context, "INSTREAM size limit exceeded. ERROR\0") == {:error, :size_limit}
    end

    test "FOUND counts", context do
      assert early(context, "stream: Eicar FOUND\0") == {:infected, "Eicar"}
    end

    test "hanging up is an error", context do
      assert scan(context, [early: fn _socket -> :ok end], bytes: @big) ==
               {:error, :connection_lost}
    end
  end

  describe "the connection" do
    test "nothing listening is unreachable", context do
      path = file(context, "hello, world")
      # A port no test can be given: port 1 is not in the ephemeral range.

      assert Clamd.scan(path, [host: "127.0.0.1", port: 1], deadline(5_000)) ==
               {:error, :unreachable}

      assert Clamd.scan(path, [socket: "/tmp/kiln-no-such.sock"], deadline(5_000)) ==
               {:error, :unreachable}
    end

    test "a name is looked up", context do
      clamd = FakeClamd.start(:tcp, reply: "stream: OK\0")
      config = Keyword.put(clamd.config, :host, "localhost")
      assert Clamd.scan(file(context, "hello, world"), config, deadline(5_000)) == :clean
    end

    test "a connection closed at once is an error", context do
      assert {:error, reason} = scan(context, on_accept: fn _socket -> :ok end)
      assert reason in [:connection_lost, :unexpected_reply]
    end

    test "a deadline already past sends nothing", context do
      assert scan(context, [reply: "stream: OK\0"], ms: 0) == {:error, :timeout}
      refute_received {:clamd, :stream, _bytes, _sizes}
    end
  end

  describe "the file" do
    test "missing, a directory, or unreadable is an error, and nothing is sent", context do
      clamd = FakeClamd.start(:tcp, reply: "stream: OK\0")
      missing = Path.join(context.tmp_dir, "missing")

      for path <- [missing, context.tmp_dir, "/dev/null"] do
        assert Clamd.scan(path, clamd.config, deadline(5_000)) == {:error, :unreadable_file}
      end

      refute_received {:clamd, :connected}
    end

    test "clamd says OK to 5 bytes or fewer without looking, so they are refused", context do
      assert scan(context, [reply: "stream: OK\0"], bytes: "") == {:error, :too_small}
      assert scan(context, [reply: "stream: OK\0"], bytes: "12345") == {:error, :too_small}
      assert scan(context, [reply: "stream: OK\0"], bytes: "123456") == :clean
    end

    test "one that grows or shrinks while it is read is refused, and never finished",
         context do
      for {name, change} <- [
            grows: fn path -> File.write!(path, "more", [:append]) end,
            shrinks: fn path -> File.write!(path, "less") end
          ] do
        # The client has opened the file by the time it connects, and is held
        # up by a peer that reads nothing until the file has changed.
        path = file(context, @big)
        test = self()

        hold = fn socket ->
          change.(path)
          drain(socket, test)
        end

        clamd = FakeClamd.start(:tcp, on_accept: hold)

        assert {name, Clamd.scan(path, clamd.config, deadline(5_000))} ==
                 {name, {:error, :unreadable_file}}
      end
    end
  end

  defp drain(socket, test) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, _data} -> drain(socket, test)
      {:error, _closed} -> :ok
    end
  end

  describe "status/2" do
    defp status(opts, ms \\ 5_000) do
      Clamd.status(FakeClamd.start(opts[:transport] || :tcp, opts).config, deadline(ms))
    end

    test "names the version and the date of the signatures" do
      for transport <- [:tcp, :socket] do
        assert status(
                 transport: transport,
                 version: "ClamAV 1.4.1/27500/Tue Dec 24 08:12:34 2026\0"
               ) ==
                 {:ok, %{version: "ClamAV 1.4.1", signatures_at: ~N[2026-12-24 08:12:34]}}
      end

      assert {:ok, %{signatures_at: ~N[2026-12-04 08:12:34]}} =
               status(version: "ClamAV 1.4.1/27500/Fri Dec  4 08:12:34 2026\0")
    end

    test "no date, or one it cannot read, is no date" do
      for version <- [
            "ClamAV 1.4.1\0",
            "ClamAV 1.4.1/27500\0",
            "ClamAV 1.4.1/27500/yesterday\0",
            "ClamAV 1.4.1/27500/Tue Dec 34 08:12:34 2026\0"
          ] do
        assert status(version: version) ==
                 {:ok, %{version: "ClamAV 1.4.1", signatures_at: nil}}
      end
    end

    test "anything else is an error" do
      assert status(ping: "NOPE\0", version: "ClamAV 1\0") == {:error, :unexpected_reply}
      assert status(version: "nginx\0") == {:error, :unexpected_reply}

      assert status([on_accept: fn _socket -> Process.sleep(:infinity) end], 200) ==
               {:error, :timeout}
    end
  end
end
