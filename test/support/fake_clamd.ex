defmodule KilnCMS.FakeClamd do
  @moduledoc """
  Stands in for ClamAV's `clamd`, on a local TCP port or a Unix socket, and
  speaks enough of its protocol to test `KilnCMS.AntiVirus.Clamd`.

      clamd = KilnCMS.FakeClamd.start(:tcp, reply: "stream: OK\\0")
      clamd.config   # => [host: "127.0.0.1", port: 51234]
      assert_receive {:clamd, :stream, bytes, chunk_sizes}

  Options:

    * `:reply` — what a whole `INSTREAM` is answered. A binary, or a function
      given the socket, to answer slowly or not at all.
    * `:early` — a function given the socket, run after the first chunk
      instead of reading the rest.
    * `:on_accept` — a function given the socket, run instead of the protocol.
    * `:ping`, `:version` — the answers to those commands.
  """

  def start(transport, opts \\ []) do
    {listener, config, path} = listen(transport)
    test = self()

    acceptor = spawn_link(fn -> accept(listener, test, opts) end)
    :ok = :gen_tcp.controlling_process(listener, acceptor)

    ExUnit.Callbacks.on_exit(fn ->
      Process.exit(acceptor, :kill)
      if path, do: File.rm(path)
    end)

    %{config: config, acceptor: acceptor}
  end

  defp listen(:tcp) do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}, backlog: 64])

    {:ok, port} = :inet.port(listener)
    {listener, [host: "127.0.0.1", port: port], nil}
  end

  # Straight under /tmp: a Unix socket's path is held to about 100 bytes, and
  # macOS's own temporary directory uses half of them.
  defp listen(:socket) do
    path = "/tmp/kiln-clamd-#{System.pid()}-#{System.unique_integer([:positive])}.sock"
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, ifaddr: {:local, path}])
    {listener, [socket: path], path}
  end

  defp accept(listener, test, opts) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        handler = spawn_link(fn -> receive(do: (:go -> serve(socket, test, opts))) end)
        :ok = :gen_tcp.controlling_process(socket, handler)
        send(handler, :go)
        accept(listener, test, opts)

      {:error, _closed} ->
        :ok
    end
  end

  defp serve(socket, test, opts) do
    send(test, {:clamd, :connected})

    if on_accept = opts[:on_accept] do
      on_accept.(socket)
    else
      case command(socket, "") do
        "zINSTREAM" -> instream(socket, test, opts)
        "zPING" -> answer(socket, Keyword.get(opts, :ping, "PONG\0"))
        "zVERSION" -> answer(socket, opts[:version])
      end
    end

    :gen_tcp.close(socket)
  end

  defp command(socket, read) do
    case :gen_tcp.recv(socket, 1) do
      {:ok, "\0"} -> read
      {:ok, byte} -> command(socket, read <> byte)
      {:error, _closed} -> exit(:normal)
    end
  end

  defp instream(socket, test, opts) do
    if early = opts[:early] do
      {:ok, _chunk} = chunk(socket)
      early.(socket)
    else
      case chunks(socket, []) do
        {:ok, chunks} ->
          sizes = Enum.map(chunks, &byte_size/1)
          send(test, {:clamd, :stream, IO.iodata_to_binary(chunks), sizes})
          answer(socket, opts[:reply])

        :aborted ->
          send(test, {:clamd, :aborted})
      end
    end
  end

  defp chunks(socket, read) do
    case chunk(socket) do
      {:ok, ""} -> {:ok, Enum.reverse(read)}
      {:ok, chunk} -> chunks(socket, [chunk | read])
      {:error, _closed} -> :aborted
    end
  end

  defp chunk(socket) do
    case :gen_tcp.recv(socket, 4) do
      {:ok, <<0::32>>} -> {:ok, ""}
      {:ok, <<size::32>>} -> :gen_tcp.recv(socket, size)
      {:error, reason} -> {:error, reason}
    end
  end

  defp answer(socket, reply) when is_function(reply, 1), do: reply.(socket)
  defp answer(socket, reply) when is_binary(reply), do: :gen_tcp.send(socket, reply)
end
