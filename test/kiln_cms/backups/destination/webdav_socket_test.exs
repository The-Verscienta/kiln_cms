defmodule KilnCMS.Backups.Destination.WebdavSocketTest do
  @moduledoc """
  A WebDAV destination's requests on a real socket (#2222): what a
  `Req.Test` stub can't show. A TLS server on loopback, with a certificate
  for `webdav.test` from a test authority, reads the bytes the client
  sends and answers by hand:

    * a `PUT` streamed from disk carries `content-length` and is not
      chunked, and the whole file arrives;
    * the pinned connection asks for the name by SNI, sends it as `Host`,
      and a `MOVE`'s `Destination` names it too;
    * a server that answers `413` before the body is sent and closes;
    * a certificate for another name, or from an authority not trusted, is
      a permanent error.

  The client is pinned to loopback by hand (the test env resolves no
  names), and the test authority is trusted through the adapter's
  `req_options` config, which replaces the `Req.Test` stub here: so
  `async: false`.
  """
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000
  @moduletag :capture_log
  @moduletag :tmp_dir

  alias KilnCMS.Backups.Destination.Webdav
  alias KilnCMS.Backups.Destination.Webdav.{Client, Errors, Target}

  @loopback {127, 0, 0, 1}
  @name "webdav.test"

  setup do
    previous = Application.get_env(:kiln_cms, Webdav)
    on_exit(fn -> Application.put_env(:kiln_cms, Webdav, previous) end)
    :ok
  end

  # A TLS server presenting a certificate for `name`, answering each request
  # with `answer.(request, socket)`. Every request read is sent to the test
  # as `{:request, request}`, and the name SNI asked for as `{:sni, name}`.
  defp serve!(answer, name \\ @name) do
    san = {:Extension, {2, 5, 29, 17}, false, [dNSName: to_charlist(name)]}
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: key, intermediates: [], peer: key}

    %{server_config: server, client_config: client} =
      :public_key.pkix_test_data(%{
        server_chain: %{chain | peer: [extensions: [san]] ++ key},
        client_chain: chain
      })

    test = self()

    sni = fn asked ->
      send(test, {:sni, to_string(asked)})
      []
    end

    {:ok, listener} =
      :ssl.listen(
        0,
        [ip: @loopback, mode: :binary, active: false, reuseaddr: true, sni_fun: sni] ++ server
      )

    on_exit(fn -> :ssl.close(listener) end)
    start_supervised!({Task, fn -> accept(listener, test, answer) end})
    {:ok, {_address, port}} = :ssl.sockname(listener)

    %{port: port, trusted: client[:cacerts]}
  end

  defp accept(listener, test, answer) do
    with {:ok, socket} <- :ssl.transport_accept(listener, 30_000) do
      pid = spawn(fn -> connection(socket, test, answer) end)
      :ssl.controlling_process(socket, pid)
      send(pid, :go)
      accept(listener, test, answer)
    end
  end

  defp connection(socket, test, answer) do
    receive do
      :go -> :ok
    end

    with {:ok, socket} <- :ssl.handshake(socket, 10_000) do
      serve_requests(socket, test, answer, "")
    end
  end

  defp serve_requests(socket, test, answer, buffer) do
    case read_head(socket, buffer) do
      {:ok, head, rest} ->
        request = parse_head(head)
        send(test, {:request, request})

        case answer.(request, socket, rest) do
          {:keep, rest} -> serve_requests(socket, test, answer, rest)
          :close -> :ssl.close(socket)
        end

      :closed ->
        :ok
    end
  end

  defp read_head(socket, buffer) do
    case :binary.split(buffer, "\r\n\r\n") do
      [head, rest] ->
        {:ok, head, rest}

      [_partial] ->
        case :ssl.recv(socket, 0, 15_000) do
          {:ok, data} -> read_head(socket, buffer <> data)
          {:error, _reason} -> :closed
        end
    end
  end

  defp parse_head(head) do
    [line | headers] = String.split(head, "\r\n")
    [method, path, _version] = String.split(line, " ")

    %{
      method: method,
      path: path,
      headers:
        Enum.map(headers, fn header ->
          [name, value] = String.split(header, ":", parts: 2)
          {String.downcase(name), String.trim(value)}
        end)
    }
  end

  # Reads exactly `length` body bytes after `rest`, answering how many came.
  defp read_body(_socket, rest, length) when byte_size(rest) >= length do
    <<_body::binary-size(^length), more::binary>> = rest
    {length, more}
  end

  defp read_body(socket, rest, length) do
    case :ssl.recv(socket, 0, 15_000) do
      {:ok, data} -> read_body(socket, rest <> data, length)
      {:error, _reason} -> {byte_size(rest), ""}
    end
  end

  defp header(request, name),
    do: List.keyfind(request.headers, name, 0) |> then(&(&1 && elem(&1, 1)))

  defp respond(socket, status, extra \\ "") do
    :ssl.send(socket, "HTTP/1.1 #{status} X\r\ncontent-length: 0\r\n#{extra}\r\n")
  end

  # Received bodies are counted, then answered 201.
  defp counting(test) do
    fn request, socket, rest ->
      length = String.to_integer(header(request, "content-length") || "0")
      {got, more} = read_body(socket, rest, length)
      send(test, {:body_bytes, got})
      respond(socket, 201)
      {:keep, more}
    end
  end

  defp client!(server, trusted \\ :server) do
    authorities = if trusted == :server, do: server.trusted, else: trusted

    Application.put_env(:kiln_cms, Webdav,
      req_options: [connect_options: [transport_opts: [cacerts: authorities]]]
    )

    {:ok, target} =
      Target.parse(
        %{"url" => "https://#{@name}:#{server.port}/dav/kiln", "username" => "alice"},
        []
      )

    %Client{
      target: target,
      username: "alice",
      password: "app-password-123",
      pinned: @loopback,
      connect_timeout: 10_000,
      receive_timeout: 30_000
    }
  end

  defp big_file!(dir, bytes) do
    path = Path.join(dir, "big")
    File.write!(path, :binary.copy(<<7>>, bytes))
    path
  end

  test "a PUT from disk carries content-length, is not chunked, and arrives whole", %{
    tmp_dir: dir
  } do
    server = serve!(counting(self()))
    client = client!(server)
    bytes = 3 * 1024 * 1024 + 17
    url = Target.file_url(client.target, "db", "kiln-db-20261210-000000.dump.partial")

    assert {:ok, %{status: 201}} =
             Client.request(client, :put, url,
               body: File.stream!(big_file!(dir, bytes), 1024 * 1024),
               headers: [{"content-length", Integer.to_string(bytes)}]
             )

    assert_receive {:request, request}, 10_000
    assert request.method == "PUT"
    assert header(request, "content-length") == Integer.to_string(bytes)
    assert header(request, "transfer-encoding") == nil
    assert_received {:body_bytes, ^bytes}

    # Pinned to loopback, the name still goes by SNI and in Host.
    assert_received {:sni, @name}
    assert header(request, "host") == "#{@name}:#{server.port}"
    assert header(request, "authorization") == "Basic " <> Base.encode64("alice:app-password-123")
  end

  test "a MOVE's Destination names the host as typed, never the pinned address" do
    server = serve!(counting(self()))
    client = client!(server)
    from = Target.file_url(client.target, "db", "kiln-db-20261210-000000.dump.partial")
    to = Target.file_url(client.target, "db", "kiln-db-20261210-000000.dump")

    assert {:ok, %{status: 201}} =
             Client.request(client, :move, from,
               headers: [{"destination", to}, {"overwrite", "T"}]
             )

    assert_receive {:request, request}, 10_000
    assert request.method == "MOVE"
    assert request.path == "/dav/kiln/db/kiln-db-20261210-000000.dump.partial"

    assert header(request, "destination") ==
             "https://#{@name}:#{server.port}#{URI.parse(to).path}"

    refute header(request, "destination") =~ "127.0.0.1"
    assert header(request, "overwrite") == "T"
  end

  test "a 413 sent before the body, then a closed connection", %{tmp_dir: dir} do
    refuse = fn _request, socket, _rest ->
      respond(socket, 413, "connection: close\r\n")
      :close
    end

    server = serve!(refuse)
    client = client!(server)
    bytes = 64 * 1024 * 1024
    url = Target.file_url(client.target, "db", "kiln-db-20261210-000000.dump.partial")

    result =
      Client.request(client, :put, url,
        body: File.stream!(big_file!(dir, bytes), 1024 * 1024),
        headers: [{"content-length", Integer.to_string(bytes)}]
      )

    assert_receive {:request, %{method: "PUT"}}, 10_000

    # What the client sees depends on whether the server's answer is read
    # before the send fails on the closed socket: the 413 itself (a
    # permanent "too large"), or a closed connection (transient). Either is
    # an error, and neither repeats anything the server sent. On Mint 1.11
    # and OTP 29 it is the closed connection: the 413 is never read.

    case result do
      {:error, %Errors.Error{class: :permanent, status: 413, message: message}} ->
        assert message =~ "too large"

      {:error, %Errors.Error{class: :transient, status: nil, message: message}} ->
        assert message =~ "couldn't reach the server"
    end
  end

  test "a certificate for another name is permanent" do
    server = serve!(counting(self()), "other.test")
    client = client!(server)

    assert {:error, %Errors.Error{class: :permanent, message: message}} =
             Client.request(client, :propfind, Target.collection_url(client.target))

    assert message =~ "the server's certificate couldn't be verified"
  end

  test "a certificate from an authority not trusted is permanent" do
    server = serve!(counting(self()))
    client = client!(server, :public_key.cacerts_get())

    assert {:error, %Errors.Error{class: :permanent, message: message}} =
             Client.request(client, :get, Target.file_url(client.target, "db", "x"))

    assert message =~ "self-signed certificates aren't supported yet"
  end
end
