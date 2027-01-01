defmodule KilnCMS.Crypto.CheckTest do
  # Not async: the SFTP probe reads the app-wide private-hosts list, which
  # these tests widen to 127.0.0.1.
  use ExUnit.Case, async: false

  alias KilnCMS.Backups.Destination.Sftp
  alias KilnCMS.Crypto.{Capabilities, Check}
  alias KilnCMS.Crypto.Check.Row
  alias KilnCMS.Test.NoMiddleboxTLSServer
  alias KilnCMS.Test.SftpServer

  @hybrid_tls :x25519mlkem768
  @hybrid_ssh :"mlkem768x25519-sha256"

  @classical %Capabilities{
    openssl: "OpenSSL 3.0.22",
    kems: [],
    signatures: [],
    tls_groups: [:x25519],
    ssh_kex: [:"curve25519-sha256"]
  }

  # The probes need this node to offer the hybrid. CI's OTP may be built
  # against an older OpenSSL; there, only the paths that need no hybrid run.
  @capable Capabilities.post_quantum_key_exchange?(Capabilities.report())

  setup_all do
    {:ok, _} = Application.ensure_all_started([:ssl, :ssh])
    :ok
  end

  describe "run/1" do
    test "skips every probe, and says why, when this node can't offer the hybrid" do
      rows =
        Check.run(
          capabilities: @classical,
          targets: [{:tls, "Site (inbound)", "127.0.0.1", 1}]
        )

      assert [%Row{check: "This node", status: :fail} = node, site] = rows
      assert node.fix =~ "OpenSSL older than 3.5"
      assert %Row{check: "Site (inbound)", status: :skipped, target: "127.0.0.1:1"} = site
      refute Check.passed?(rows)
    end

    test "names an unknown OpenSSL rather than crashing the report" do
      rows = Check.run(capabilities: %{@classical | openssl: nil}, targets: [])

      assert [%Row{target: "OpenSSL version unknown"}] = rows
      assert is_list(Check.format(rows))
    end

    test "passes rows that need no probe straight through" do
      skipped = %Row{check: "SMTP relay", target: "-", status: :skipped, detail: "not SMTP"}
      assert [_node, ^skipped] = Check.run(capabilities: @classical, targets: [skipped])
    end

    if @capable do
      test "reports an unreachable host as unreachable, not as a refusal" do
        port = closed_port()

        assert [_node, %Row{status: :unreachable, detail: detail, fix: fix}] =
                 Check.run(targets: [{:tls, "Site (inbound)", "127.0.0.1", port}])

        assert detail =~ "couldn't connect"
        assert fix =~ "can reach 127.0.0.1:#{port}"
      end
    end
  end

  describe "targets/1" do
    test "reads the site, Postgres and the relay from the configuration it is given" do
      assert [
               {:tls, "Site (inbound)", "cms.example.com", 443},
               {:postgres, "Postgres", "db.internal", 5433, {:tls, []}},
               {:smtp, "SMTP relay", "smtp.example.com", 587, :starttls}
             ] =
               Check.targets(
                 site: "cms.example.com",
                 repo_config: [hostname: "db.internal", port: 5433, ssl: [verify: :verify_peer]],
                 mailer_config: [
                   adapter: Swoosh.Adapters.SMTP,
                   relay: "smtp.example.com",
                   port: 587,
                   tls: :always
                 ],
                 destinations: fn -> {:ok, []} end
               )
    end

    test "takes an IPv6 site in brackets, with or without a port" do
      for {site, port} <- [{"[2001:db8::1]:8443", 8443}, {"[2001:db8::1]", 443}] do
        assert [{:tls, _, "2001:db8::1", ^port} | _] =
                 Check.targets(
                   site: site,
                   repo_config: [socket_dir: "/tmp"],
                   mailer_config: [adapter: Swoosh.Adapters.Local],
                   destinations: fn -> {:ok, []} end
                 )
      end
    end

    test "carries the repo's own middlebox flag and TLS versions, and nothing else of its ssl" do
      for {ssl, expected} <- [
            {true, []},
            {[verify: :verify_none, cacertfile: "/ca.pem"], []},
            {[verify: :verify_none, middlebox_comp_mode: false], [middlebox_comp_mode: false]},
            {[versions: [:"tlsv1.2"], password: ~c"secret"], [versions: [:"tlsv1.2"]]}
          ] do
        assert [_site, {:postgres, _, "db", 5432, {:tls, ^expected}}, _smtp] =
                 Check.targets(
                   site: nil,
                   repo_config: [hostname: "db", ssl: ssl],
                   mailer_config: [adapter: Swoosh.Adapters.Local],
                   destinations: fn -> {:ok, []} end
                 )
      end
    end

    test "marks links Kiln opens without TLS, and relays on implicit TLS" do
      assert [_site, {:postgres, _, "db", 5432, :plain}, {:smtp, _, "relay", 25, :plain}] =
               Check.targets(
                 site: "cms.example.com:8443",
                 repo_config: [hostname: "db", ssl: false],
                 mailer_config: [adapter: Swoosh.Adapters.SMTP, relay: "relay", tls: :never],
                 destinations: fn -> {:ok, []} end
               )

      assert [{:tls, _, "cms.example.com", 8443}, _pg, {:smtp, _, "relay", 465, :implicit}] =
               Check.targets(
                 site: "cms.example.com:8443",
                 repo_config: [hostname: "db"],
                 mailer_config: [
                   adapter: Swoosh.Adapters.SMTP,
                   relay: "relay",
                   port: 465,
                   ssl: true
                 ],
                 destinations: fn -> {:ok, []} end
               )
    end

    test "skips what it cannot test: no https site, a Unix socket, direct or API mail" do
      assert [
               %Row{check: "Site (inbound)", status: :skipped},
               %Row{
                 check: "Postgres",
                 status: :skipped,
                 detail: "connects over a Unix socket" <> _
               },
               %Row{check: "SMTP relay", status: :skipped, detail: "MAIL_MODE=direct" <> _}
             ] =
               Check.targets(
                 site: nil,
                 repo_config: [socket_dir: "/var/run/postgresql"],
                 mailer_config: [adapter: KilnCMS.Mailer.DirectMX],
                 destinations: fn -> {:ok, []} end
               )

      assert [_site, _pg, %Row{status: :skipped, target: "Swoosh.Adapters.Local"}] =
               Check.targets(
                 site: nil,
                 repo_config: [socket_dir: "/tmp"],
                 mailer_config: [adapter: Swoosh.Adapters.Local],
                 destinations: fn -> {:ok, []} end
               )
    end

    test "turns each SFTP destination into a probe, and a broken one into a row" do
      good = %{
        kind: "sftp",
        name: "Offsite",
        settings: %{"host" => "backup.example.com", "username" => "kiln", "path" => "/kiln"}
      }

      broken = %{kind: "sftp", name: "Broken", settings: %{}}
      s3 = %{kind: "s3", name: "Bucket", settings: %{}}

      assert [_site, _pg, _smtp, {:ssh, ~s(SFTP backup "Offsite"), target}, row] =
               Check.targets(
                 site: nil,
                 repo_config: [socket_dir: "/tmp"],
                 mailer_config: [adapter: Swoosh.Adapters.Local],
                 destinations: fn -> {:ok, [good, s3, broken]} end
               )

      assert %Sftp.Target{host: "backup.example.com", port: 22} = target
      assert %Row{check: ~s(SFTP backup "Broken"), status: :unreachable} = row
    end

    test "reports a destination list it can't read as one unreachable row" do
      assert [_site, _pg, _smtp, %Row{check: "SFTP backups", status: :unreachable} = row] =
               Check.targets(
                 site: nil,
                 repo_config: [socket_dir: "/tmp"],
                 mailer_config: [adapter: Swoosh.Adapters.Local],
                 destinations: fn -> {:error, :no_database} end
               )

      assert row.fix =~ "bin/migrate"
    end
  end

  describe "format/2" do
    test "prints a table, a fix per failure, and the verdict" do
      rows = [
        %Row{check: "This node", target: "OpenSSL 3.5.10", status: :pass, detail: "offers it"},
        %Row{
          check: "Postgres",
          target: "db:5432",
          status: :fail,
          detail: "refuses x25519mlkem768",
          fix: "Upgrade Postgres's OpenSSL."
        },
        %Row{check: "SMTP relay", target: "-", status: :skipped, detail: "not SMTP", fix: "n/a"}
      ]

      lines = Check.format(rows, now: ~U[2026-12-14 10:00:00.123Z])

      assert hd(lines) =~ "Post-quantum key exchange check, 2026-12-14T10:00:00Z"
      assert "PASS     This node   OpenSSL 3.5.10  offers it" in lines
      assert "FAIL     Postgres    db:5432         refuses x25519mlkem768" in lines
      assert "  Postgres (db:5432): Upgrade Postgres's OpenSSL." in lines
      refute Enum.any?(lines, &(&1 =~ "n/a"))

      assert List.last(lines) ==
               "Not every link accepts hybrid post-quantum key exchange (1 pass, 1 fail, 1 skipped)."
    end

    test "says every link passed, with no fixes section, when none failed" do
      rows = [%Row{check: "This node", target: "x", status: :pass, detail: "ok"}]
      lines = Check.format(rows)

      refute "To fix:" in lines
      assert List.last(lines) =~ "Every link tested accepts"
      assert Check.passed?(rows)
    end
  end

  if @capable do
    describe "the TLS probe" do
      test "passes an edge that accepts the hybrid group" do
        port = tls_server([@hybrid_tls])

        assert %Row{status: :pass, detail: "accepts x25519mlkem768"} =
                 Check.probe({:tls, "Site (inbound)", "127.0.0.1", port}, 5_000)
      end

      test "fails an edge that offers only classical groups, with the fix" do
        port = tls_server([:x25519, :secp256r1])

        assert %Row{status: :fail, detail: "refuses x25519mlkem768" <> _, fix: fix} =
                 Check.probe({:tls, "Site (inbound)", "127.0.0.1", port}, 5_000)

        assert fix =~ "load balancer, CDN or reverse proxy"
      end

      # #4075: browsers connect to an edge that leaves out TLS 1.3's optional
      # middlebox-compatibility message, so the probe must not call it a refusal.
      @tag :no_middlebox_hybrid
      test "passes an edge that skips the middlebox message" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519MLKEM768"])

        assert %Row{status: :pass, detail: "accepts x25519mlkem768"} =
                 Check.probe({:tls, "Site (inbound)", "127.0.0.1", server.port}, 5_000)
      end

      @tag :no_middlebox_hybrid
      test "still fails such an edge when it offers only classical groups" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519", "P-256"])

        assert %Row{status: :fail, detail: "refuses x25519mlkem768" <> _} =
                 Check.probe({:tls, "Site (inbound)", "127.0.0.1", server.port}, 5_000)
      end
    end

    describe "the Postgres probe" do
      test "upgrades after the server says S, and passes the hybrid" do
        port = upgrade_server(fn socket -> postgres_yes(socket) end, [@hybrid_tls])

        assert %Row{status: :pass} =
                 Check.probe({:postgres, "Postgres", "127.0.0.1", port, {:tls, []}}, 5_000)
      end

      test "fails a server that doesn't offer TLS" do
        port = upgrade_server(fn socket -> postgres_no(socket) end, nil)

        assert %Row{status: :fail, detail: "the server does not offer TLS at all", fix: fix} =
                 Check.probe({:postgres, "Postgres", "127.0.0.1", port, {:tls, []}}, 5_000)

        assert fix =~ "DATABASE_SSL=true"
      end

      test "calls an answer other than S or N unreachable, not a missing TLS" do
        port = upgrade_server(fn socket -> postgres_answer(socket, "E") end, nil)

        assert %Row{status: :unreachable, detail: "unexpected answer" <> _} =
                 Check.probe({:postgres, "Postgres", "127.0.0.1", port, {:tls, []}}, 5_000)
      end

      test "fails a link Kiln opens in the clear even when the server accepts the hybrid" do
        port = upgrade_server(fn socket -> postgres_yes(socket) end, [@hybrid_tls])

        assert %Row{status: :fail, detail: detail, fix: fix} =
                 Check.probe({:postgres, "Postgres", "127.0.0.1", port, :plain}, 5_000)

        assert detail =~
                 "it accepts the hybrid, but Kiln connects without TLS (DATABASE_SSL=false)"

        assert fix =~ "Remove DATABASE_SSL=false"
      end

      # #4075: the probe waits for the middlebox message when Kiln's own
      # connection does, so a pass means that connection gets through. Each
      # case runs Postgrex's own options against the same kind of server.
      @tag :no_middlebox_hybrid
      test "fails a server that skips the middlebox message, and says that is why" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519MLKEM768"])

        assert %Row{status: :fail, detail: detail, fix: fix} =
                 postgres_probe(NoMiddleboxTLSServer.postgres_front!(server), [])

        assert detail =~ "accepts x25519mlkem768, but leaves out"
        assert detail =~ "Kiln's Postgres connection waits for"
        refute detail =~ "refuses"
        assert fix =~ "KilnCMS.Repo, ssl: [middlebox_comp_mode: false]"

        refute postgrex_gets_through_tls?(NoMiddleboxTLSServer.postgres_front!(server), [])
      end

      @tag :no_middlebox_hybrid
      test "passes such a server once the repo turns the message off" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519MLKEM768"])
        ssl = [middlebox_comp_mode: false]

        assert %Row{status: :pass, detail: "accepts x25519mlkem768"} =
                 postgres_probe(NoMiddleboxTLSServer.postgres_front!(server), ssl)

        assert postgrex_gets_through_tls?(NoMiddleboxTLSServer.postgres_front!(server), ssl)
      end

      @tag :no_middlebox_hybrid
      test "still fails such a server when it offers only classical groups" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519", "P-256"])

        for ssl <- [[], [middlebox_comp_mode: false]] do
          assert %Row{status: :fail, detail: "refuses x25519mlkem768" <> _, fix: fix} =
                   postgres_probe(NoMiddleboxTLSServer.postgres_front!(server), ssl)

          assert fix =~ "ssl_groups"
        end
      end

      test "fails a repo limited to TLS 1.2 even when the server accepts the hybrid" do
        port = upgrade_server(fn socket -> postgres_yes(socket) end, [@hybrid_tls])

        assert %Row{status: :fail, detail: detail, fix: fix} =
                 postgres_probe(port, versions: [:"tlsv1.2"], middlebox_comp_mode: false)

        assert detail =~ "Kiln's Postgres connection leaves out TLS 1.3"
        assert fix =~ "Remove versions"
      end

      test "fails a repo whose groups leave out the hybrid" do
        port = upgrade_server(fn socket -> postgres_yes(socket) end, [@hybrid_tls])

        assert %Row{status: :fail, detail: detail, fix: fix} =
                 postgres_probe(port, supported_groups: [:x25519, :secp256r1])

        assert detail =~ "Kiln's Postgres connection leaves out x25519mlkem768 (supported_groups)"
        assert fix =~ "Remove supported_groups"
      end

      # The message is not what stops these connections, so the row must not
      # blame it.
      @tag :no_middlebox_hybrid
      test "names only the real cause when Kiln's connection has no TLS or no TLS 1.3" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519MLKEM768"])

        for {mode, cause} <- [
              {:plain, "Kiln connects without TLS"},
              {{:tls, [versions: [:"tlsv1.2"]]}, "leaves out TLS 1.3 (versions)"}
            ] do
          front = NoMiddleboxTLSServer.postgres_front!(server)

          assert %Row{status: :fail, detail: detail, fix: fix} =
                   Check.probe({:postgres, "Postgres", "127.0.0.1", front, mode}, 5_000)

          assert detail =~ cause
          refute detail =~ "waits for"
          refute fix =~ "middlebox_comp_mode"
        end
      end

      test "passes a repo whose versions include TLS 1.3" do
        port = upgrade_server(fn socket -> postgres_yes(socket) end, [@hybrid_tls])

        assert %Row{status: :pass} =
                 postgres_probe(port, versions: [:"tlsv1.2", :"tlsv1.3"])
      end
    end

    describe "the SMTP probe" do
      test "says EHLO and STARTTLS, then passes the hybrid" do
        port = upgrade_server(&smtp_starttls(&1, true), [@hybrid_tls])

        assert %Row{status: :pass} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", port, :starttls}, 5_000)
      end

      test "fails a relay that refuses the hybrid after STARTTLS" do
        port = upgrade_server(&smtp_starttls(&1, true), [:x25519])

        assert %Row{status: :fail, fix: fix} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", port, :starttls}, 5_000)

        assert fix =~ "mail provider"
      end

      test "reads a relay that ends its lines with a bare LF" do
        port = upgrade_server(&smtp_starttls(&1, true, "\n"), [@hybrid_tls])

        assert %Row{status: :pass} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", port, :starttls}, 5_000)
      end

      test "fails a relay that offers no STARTTLS" do
        port = upgrade_server(&smtp_starttls(&1, false), nil)

        assert %Row{status: :fail, detail: "the relay does not offer STARTTLS"} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", port, :starttls}, 5_000)
      end

      # #4053: GnuTLS-built Exim leaves out TLS 1.3's optional
      # middlebox-compatibility message. Kiln's relay connection turns the
      # mode off, and so must the probe, or it reports a relay that accepts
      # the hybrid as refusing it.
      @tag :no_middlebox_hybrid
      test "passes a relay that skips the middlebox message, on STARTTLS and implicit TLS" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519MLKEM768"])
        front = NoMiddleboxTLSServer.starttls_front!(server)

        assert %Row{status: :pass, detail: "accepts x25519mlkem768"} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", front, :starttls}, 5_000)

        assert %Row{status: :pass, detail: "accepts x25519mlkem768"} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", server.port, :implicit}, 5_000)
      end

      @tag :no_middlebox_hybrid
      test "still fails such a relay when it offers only classical groups" do
        server = NoMiddleboxTLSServer.start!(groups: ["X25519", "P-256"])
        front = NoMiddleboxTLSServer.starttls_front!(server)

        assert %Row{status: :fail, detail: "refuses x25519mlkem768" <> _} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", front, :starttls}, 5_000)
      end

      test "goes straight to TLS on a relay with implicit TLS" do
        port = tls_server([@hybrid_tls])

        assert %Row{status: :pass} =
                 Check.probe({:smtp, "SMTP relay", "127.0.0.1", port, :implicit}, 5_000)
      end
    end

    describe "the SFTP probe" do
      setup do
        previous = Application.get_env(:kiln_cms, Sftp, [])
        Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
        on_exit(fn -> Application.put_env(:kiln_cms, Sftp, previous) end)
      end

      test "passes a server that accepts the hybrid key exchange, without logging in" do
        server = SftpServer.start!(kex: [@hybrid_ssh, :"curve25519-sha256"])
        on_exit(fn -> SftpServer.stop(server) end)

        assert %Row{status: :pass, detail: "accepts mlkem768x25519-sha256"} =
                 Check.probe(ssh_target(server), 5_000)

        refute_received {:sftp_auth, _method, _user}
      end

      test "fails a server that offers only classical key exchanges" do
        server = SftpServer.start!(kex: [:"curve25519-sha256"])
        on_exit(fn -> SftpServer.stop(server) end)

        assert %Row{status: :fail, detail: "refuses mlkem768x25519-sha256", fix: fix} =
                 Check.probe(ssh_target(server), 5_000)

        assert fix =~ "OpenSSH 9.9"
      end
    end
  end

  ## Servers

  defp postgres_probe(port, ssl),
    do: Check.probe({:postgres, "Postgres", "127.0.0.1", port, {:tls, ssl}}, 5_000)

  # Kiln's own way in: Postgrex, with the repo's `ssl:` options. The server
  # speaks TLS and no Postgres, so the connection never opens; what counts is
  # whether it ends in the TLS handshake or after it.
  defp postgrex_gets_through_tls?(port, ssl) do
    options = [
      hostname: "127.0.0.1",
      port: port,
      username: "kiln",
      database: "kiln",
      types: nil,
      timeout: 2_000,
      ssl: [verify: :verify_none] ++ ssl
    ]

    # In a process of its own: it makes its caller trap exits.
    {:error, error} =
      fn -> Postgrex.Protocol.connect(options) end |> Task.async() |> Task.await(10_000)

    case Exception.message(error) do
      # `s_server` got past the handshake and never answers a Postgres startup.
      "ssl recv" <> _ -> true
      "ssl connect: " <> reason -> not (reason =~ "middlebox_assert") and flunk(reason)
      other -> flunk("not a TLS result: #{other}")
    end
  end

  defp ssh_target(server) do
    {:ok, target} =
      Sftp.Target.parse(%{
        "host" => "127.0.0.1",
        "port" => server.port,
        "username" => "kiln",
        "path" => "/backups"
      })

    {:ssh, "SFTP backup", target}
  end

  defp server_tls_options(groups) do
    # P-256 signed with SHA-256: pkix_test_data's defaults may pick a curve,
    # or sign with SHA-1, that TLS 1.3 refuses, and the handshake then fails
    # whatever the groups.
    key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
    chain = %{root: key, intermediates: [], peer: key}
    data = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

    data[:server_config] ++ [versions: [:"tlsv1.3"], supported_groups: groups]
  end

  # A TLS listener offering `groups`, for one connection.
  defp tls_server(groups) do
    {:ok, listen} = :ssl.listen(0, [:binary, active: false] ++ server_tls_options(groups))
    {:ok, {_ip, port}} = :ssl.sockname(listen)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :ssl.transport_accept(listen)
         _ = :ssl.handshake(socket, 5_000)
         Process.sleep(:infinity)
       end},
      id: make_ref()
    )

    port
  end

  # A TCP listener that runs `speak` and then, when `groups` is a list,
  # starts TLS on the same socket.
  defp upgrade_server(speak, groups) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listen)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listen)
         speak.(socket)
         if groups, do: _ = :ssl.handshake(socket, server_tls_options(groups), 5_000)
         Process.sleep(:infinity)
       end},
      id: make_ref()
    )

    port
  end

  defp postgres_yes(socket) do
    {:ok, <<8::32, 1234::16, 5679::16>>} = :gen_tcp.recv(socket, 8, 5_000)
    :ok = :gen_tcp.send(socket, "S")
  end

  defp postgres_no(socket), do: postgres_answer(socket, "N")

  defp postgres_answer(socket, answer) do
    {:ok, _request} = :gen_tcp.recv(socket, 8, 5_000)
    :ok = :gen_tcp.send(socket, answer)
  end

  defp smtp_starttls(socket, starttls?, eol \\ "\r\n") do
    :ok = :inet.setopts(socket, packet: :line)
    :ok = :gen_tcp.send(socket, "220 relay ESMTP" <> eol)
    {:ok, "EHLO " <> _} = :gen_tcp.recv(socket, 0, 5_000)
    extensions = if starttls?, do: "250-STARTTLS" <> eol, else: ""
    :ok = :gen_tcp.send(socket, "250-relay" <> eol <> extensions <> "250 SIZE 1000" <> eol)

    if starttls? do
      {:ok, "STARTTLS\r\n"} = :gen_tcp.recv(socket, 0, 5_000)
      :ok = :gen_tcp.send(socket, "220 go ahead" <> eol)
      :ok = :inet.setopts(socket, packet: :raw)
    end
  end

  defp closed_port do
    {:ok, listen} = :gen_tcp.listen(0, [])
    {:ok, port} = :inet.port(listen)
    :ok = :gen_tcp.close(listen)
    port
  end
end
