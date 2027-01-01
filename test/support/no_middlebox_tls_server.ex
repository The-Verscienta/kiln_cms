defmodule KilnCMS.Test.NoMiddleboxTLSServer do
  @moduledoc """
  A local TLS 1.3 server that leaves out the middlebox-compatibility
  ChangeCipherSpec, as GnuTLS-built Exim does (#4053). It is `openssl
  s_server -no_middlebox` on a loopback port: OTP's own TLS server can't play
  the part, because it sends the message to any client that asks for it,
  whatever its `middlebox_comp_mode`.

  Nothing here leaves the machine.

      server = NoMiddleboxTLSServer.start!()
      :ssl.connect(~c"127.0.0.1", server.port, [cacerts: server.cacerts, ...])

  The certificate is for `hostname/0`, signed by a throwaway CA that
  `start!/1` returns as `cacerts`. `starttls_front!/1` and `postgres_front!/1`
  put an SMTP `STARTTLS` conversation or Postgres's TLS request in front of a
  server, for a client that upgrades a plain connection.
  """

  import ExUnit.Callbacks, only: [on_exit: 1]

  @hostname "smtp.example.com"
  @hybrid "X25519MLKEM768"

  @doc "The name the server's certificate is issued for."
  def hostname, do: @hostname

  @doc "The `openssl` binary, or `nil` when the machine has none."
  def openssl, do: System.find_executable("openssl")

  @doc """
  Whether tests that need the server can run here: there is an `openssl`
  binary and its `s_server` knows `-no_middlebox` (LibreSSL's, which macOS
  ships as `/usr/bin/openssl`, does not).
  """
  def available? do
    case openssl() do
      nil ->
        false

      openssl ->
        case System.cmd(openssl, ["s_server", "-help"], stderr_to_stdout: true) do
          {output, _status} -> output =~ "-no_middlebox"
        end
    end
  end

  @doc "Whether the `openssl` binary can offer the hybrid group `x25519mlkem768`."
  def hybrid? do
    available?() and
      case System.cmd(openssl(), ["list", "-kem-algorithms"], stderr_to_stdout: true) do
        {output, 0} -> output =~ @hybrid
        _unsupported -> false
      end
  end

  @doc """
  Starts the server and returns `%{port: port, cacerts: [der]}`. It is stopped
  when the test ends.

  ## Options

    * `:groups` - the key exchange groups it offers, in OpenSSL's spelling
      (`["X25519MLKEM768"]`). OpenSSL's defaults when not given.
    * `:middlebox` - `true` for a server that does send the message. Default
      `false`.
  """
  def start!(opts \\ []) do
    {:ok, _} = Application.ensure_all_started(:ssl)
    {cert_pem, key_pem, cacerts} = certificate()

    dir = Path.join(System.tmp_dir!(), "kiln-no-middlebox-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    cert = Path.join(dir, "cert.pem")
    key = Path.join(dir, "key.pem")
    File.write!(cert, cert_pem)
    File.write!(key, key_pem)
    File.chmod!(key, 0o600)

    # Registered before the server starts, so a start that fails leaves no
    # key behind.
    on_exit(fn -> File.rm_rf!(dir) end)

    # Port 0: the kernel picks one and `s_server` keeps it, so nothing else can
    # take it in between (#4077).
    args =
      ["s_server", "-accept", "127.0.0.1:0", "-cert", cert, "-key", key, "-tls1_3"] ++
        if(opts[:middlebox], do: [], else: ["-no_middlebox"]) ++
        case opts[:groups] do
          nil -> []
          groups -> ["-groups", Enum.join(groups, ":")]
        end

    port =
      Port.open({:spawn_executable, openssl()}, [
        :binary,
        :stderr_to_stdout,
        :exit_status,
        args: args
      ])

    # `nil` when openssl has exited already; `await_accept/2` then says why.
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> on_exit(fn -> kill(os_pid) end)
      nil -> :ok
    end

    %{port: await_accept(port, ""), cacerts: cacerts}
  end

  @doc """
  Puts an SMTP server in front of `server`: it answers `EHLO` and `STARTTLS`
  in the clear, then passes every byte to and from the TLS server. Returns
  its port. One connection.
  """
  def starttls_front!(server) do
    front!(server, fn client ->
      :ok = :inet.setopts(client, packet: :line)
      :ok = :gen_tcp.send(client, "220 relay ESMTP\r\n")
      {:ok, "EHLO " <> _} = :gen_tcp.recv(client, 0, 5_000)
      :ok = :gen_tcp.send(client, "250-relay\r\n250-STARTTLS\r\n250 SIZE 1000\r\n")
      {:ok, "STARTTLS\r\n"} = :gen_tcp.recv(client, 0, 5_000)
      :ok = :gen_tcp.send(client, "220 go ahead\r\n")
    end)
  end

  @doc """
  Puts Postgres's TLS request in front of `server`: it answers `S` (yes) to an
  `SSLRequest`, then passes every byte to and from the TLS server. Returns its
  port. One connection.
  """
  def postgres_front!(server) do
    front!(server, fn client ->
      {:ok, <<8::32, 1234::16, 5679::16>>} = :gen_tcp.recv(client, 8, 5_000)
      :ok = :gen_tcp.send(client, "S")
    end)
  end

  # `speak` holds the conversation in the clear that comes before TLS.
  defp front!(%{port: backend}, speak) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    ExUnit.Callbacks.start_supervised!(
      {Task,
       fn ->
         {:ok, client} = :gen_tcp.accept(listen)
         :ok = speak.(client)

         {:ok, server} = :gen_tcp.connect(~c"127.0.0.1", backend, [:binary, active: false])
         :ok = :inet.setopts(client, packet: :raw, active: true)
         :ok = :inet.setopts(server, active: true)
         relay(client, server)
       end},
      id: make_ref()
    )

    port
  end

  defp relay(client, server) do
    receive do
      {:tcp, ^client, data} ->
        _ = :gen_tcp.send(server, data)
        relay(client, server)

      {:tcp, ^server, data} ->
        _ = :gen_tcp.send(client, data)
        relay(client, server)

      {:tcp_closed, ^client} ->
        :gen_tcp.close(server)

      {:tcp_closed, ^server} ->
        :gen_tcp.close(client)
    end
  end

  # The shell's builtin: a slim container (the release builder image) has no
  # `kill` binary.
  defp kill(os_pid) when is_integer(os_pid) do
    _ = System.cmd("sh", ["-c", "kill -9 #{os_pid}"], stderr_to_stdout: true)
    :ok
  end

  # `s_server` prints `ACCEPT 127.0.0.1:<port>` once it listens. The line may
  # arrive in pieces, so a port counts only once its newline is there.
  defp await_accept(port, seen) do
    receive do
      {^port, {:data, data}} ->
        seen = seen <> data

        case Regex.run(~r/ACCEPT 127\.0\.0\.1:(\d+)\r?\n/, seen) do
          [_line, number] -> String.to_integer(number)
          nil -> await_accept(port, seen)
        end

      {^port, {:exit_status, status}} ->
        raise "openssl s_server exited with #{status}: #{seen}"
    after
      10_000 -> raise "openssl s_server did not start listening: #{seen}"
    end
  end

  # P-256 signed with SHA-256: pkix_test_data's defaults may pick a curve, or
  # sign with SHA-1, that TLS 1.3 refuses.
  defp certificate do
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    name = {:Extension, {2, 5, 29, 17}, false, [dNSName: String.to_charlist(@hostname)]}

    data =
      :public_key.pkix_test_data(%{
        server_chain: %{root: key, intermediates: [], peer: key ++ [extensions: [name]]},
        client_chain: %{root: key, intermediates: [], peer: key}
      })

    server = data[:server_config]
    {type, der} = server[:key]

    {
      :public_key.pem_encode([{:Certificate, server[:cert], :not_encrypted}]),
      :public_key.pem_encode([{type, der, :not_encrypted}]),
      data[:client_config][:cacerts]
    }
  end
end
