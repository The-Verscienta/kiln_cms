defmodule KilnCMS.LoopbackReceiver do
  @moduledoc """
  A real HTTP listener on 127.0.0.1 that answers every request with an empty
  200, for a test of what the HTTP client itself refuses to send. A `Req.Test`
  stub takes the place of the client, so there the refusal never happens.

  `start/0` answers its base URL. It tells the caller of each request it
  received with `{:received, request}`, and stops with the caller's test.
  """

  def start do
    test = self()

    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(listener)
    ExUnit.Callbacks.start_supervised!({Task, fn -> accept(listener, test) end})
    "http://127.0.0.1:#{port}"
  end

  defp accept(listener, test) do
    {:ok, socket} = :gen_tcp.accept(listener)

    # A client opens the connection before it writes the request, so a refused
    # one arrives as a connection that closes without sending anything.
    case :gen_tcp.recv(socket, 0, 5_000) do
      {:ok, request} ->
        send(test, {:received, request})

        :gen_tcp.send(
          socket,
          "HTTP/1.1 200 OK\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
        )

      {:error, _closed} ->
        :ok
    end

    :gen_tcp.close(socket)
    accept(listener, test)
  end
end
