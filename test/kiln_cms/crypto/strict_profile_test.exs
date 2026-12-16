defmodule KilnCMS.Crypto.StrictProfileTest do
  @moduledoc """
  `KILN_CRYPTO_PROFILE=pq_required` (#3822): which links it restricts, what
  it does to their options, real TLS and SSH handshakes against servers with
  and without the hybrid, and the boot check. Plan items 1.2 and 1.5 of
  `docs/plans/2026-12-11-post-quantum-cryptography.md`.
  """
  # Not async: the profile is app env, and the SFTP probe reads the
  # app-wide private-hosts list.
  use ExUnit.Case, async: false

  alias KilnCMS.Crypto.{Capabilities, Strict, TLS}

  @hybrid_tls :x25519mlkem768
  @hybrid_ssh :"mlkem768x25519-sha256"
  @strict_tls [versions: [:"tlsv1.3"], supported_groups: [@hybrid_tls]]

  setup do
    previous = Application.get_env(:kiln_cms, TLS)
    on_exit(fn -> restore(TLS, previous) end)
    :ok
  end

  defp strict!, do: Application.put_env(:kiln_cms, TLS, profile: :pq_required)

  defp restore(key, nil), do: Application.delete_env(:kiln_cms, key)
  defp restore(key, value), do: Application.put_env(:kiln_cms, key, value)

  describe "KILN_CRYPTO_PROFILE" do
    test "unset or empty is pq_preferred; either name is read, case and padding aside" do
      assert TLS.env_profile!(nil) == :pq_preferred
      assert TLS.env_profile!("") == :pq_preferred
      assert TLS.env_profile!("pq_preferred") == :pq_preferred
      assert TLS.env_profile!(" PQ_Required ") == :pq_required
    end

    test "anything else raises, so a typo can't leave a strict node running classical" do
      error = assert_raise ArgumentError, fn -> TLS.env_profile!("pq_requird") end
      assert error.message =~ "pq_required"
      assert error.message =~ "security-posture.md"
    end

    test "the profile in force is the app's config, pq_preferred when unset" do
      Application.delete_env(:kiln_cms, TLS)
      assert TLS.profile() == :pq_preferred
      strict!()
      assert TLS.profile() == :pq_required
    end
  end

  describe "pq_required" do
    test "restricts Postgres, both mail relays, backups and webhooks, and nothing else" do
      assert TLS.strict_links() == [:database, :mail, :mail_site, :backups, :webhooks]

      for link <- TLS.links() do
        expected = if link in TLS.strict_links(), do: @strict_tls, else: []
        base = [verify: :verify_peer]

        assert TLS.client_opts(link, base, :pq_required) == base ++ expected
        assert TLS.client_opts(link, base, :pq_preferred) == base
      end
    end

    test "overrides a call site's own versions and groups" do
      base = [
        verify: :verify_none,
        versions: [:"tlsv1.2", :"tlsv1.3"],
        supported_groups: [:x25519]
      ]

      assert TLS.client_opts(:mail, base, :pq_required) ==
               [verify: :verify_none] ++ @strict_tls
    end

    test "limits SSH key exchange on backups and keeps the trusted host key types" do
      base = [
        user: ~c"kiln",
        preferred_algorithms: [kex: [:"curve25519-sha256"], public_key: [:"ssh-ed25519"]]
      ]

      assert TLS.ssh_opts(:backups, base, :pq_required) == [
               user: ~c"kiln",
               preferred_algorithms: [public_key: [:"ssh-ed25519"], kex: [@hybrid_ssh]]
             ]

      assert TLS.ssh_opts(:third_party, base, :pq_required) == base
    end

    test "is laid over a Req request's options last, so config req_options can't undo it" do
      strict!()

      options = [
        url: "https://hooks.example.com/x",
        connect_options: [
          timeout: 5_000,
          transport_opts: [verify: :verify_peer, versions: [:"tlsv1.2"]]
        ]
      ]

      finished = TLS.req_finalize(:webhooks, "https://hooks.example.com/x", options)

      assert finished[:connect_options][:timeout] == 5_000

      assert finished[:connect_options][:transport_opts] ==
               [verify: :verify_peer] ++ @strict_tls

      assert TLS.req_finalize(:third_party, "https://x.example.com", options) == options
      assert TLS.req_finalize(:webhooks, "http://hooks.example.com/x", options) == options
    end

    test "refuses plain http:// webhooks and backups before anything is sent" do
      assert TLS.plaintext_refusal(:webhooks, "http://hooks.example.com/x") == nil

      strict!()

      assert TLS.plaintext_refusal(:webhooks, "http://hooks.example.com/x") =~
               "refuses plain http://"

      assert TLS.plaintext_refusal(:backups, "http://dav.example.com/x") =~ "refuses"
      assert TLS.plaintext_refusal(:webhooks, "https://hooks.example.com/x") == nil
      assert TLS.plaintext_refusal(:third_party, "http://example.com/x") == nil

      assert {:error, refusal} =
               KilnCMS.SafeFetch.post("http://hooks.example.com/x", "{}", tls_link: :webhooks)

      assert refusal =~ "KILN_CRYPTO_PROFILE=pq_required"
    end

    test "a failed handshake on a strict link points at the crypto check" do
      alert = %{reason: {:tls_alert, {:handshake_failure, ~c"no shared group"}}}

      assert TLS.refusal_hint(:webhooks, alert) == ""

      strict!()

      # Webhooks: the crypto check can't test this link, and the hint says so.
      assert TLS.refusal_hint(:webhooks, alert) =~ "does not test this link"
      assert TLS.refusal_hint(:database, alert) =~ "Run `mix kiln.crypto.check`"

      # A certificate problem is not the profile's doing.
      assert TLS.refusal_hint(:webhooks, {:tls_alert, {:certificate_expired, ~c"expired"}}) == ""
      assert TLS.refusal_hint(:backups, {:tls_alert, {:unknown_ca, ~c"unknown"}}) == ""

      assert TLS.refusal_hint(:mail, {:temporary_failure, ~c"smtp.example.com", :tls_failed}) =~
               "pq_required"

      assert TLS.refusal_hint(:backups, "Key exchange failed") =~ "pq_required"
      assert TLS.refusal_hint(:third_party, alert) == ""
      assert TLS.refusal_hint(:webhooks, :econnrefused) == ""
    end
  end

  describe "where the call sites finish their Req options" do
    test "the profile goes over a config's req_options, and keeps the rest of them" do
      strict!()

      options = [
        url: "https://hooks.example.com/x",
        connect_options: [timeout: 5_000, transport_opts: [verify: :verify_peer]],
        plug: :stub,
        connect_options: [
          proxy: {:http, "proxy.internal", 3128, []},
          transport_opts: [versions: [:"tlsv1.2"]]
        ]
      ]

      finished = TLS.req_finalize(:webhooks, "https://hooks.example.com/x", options)

      assert Keyword.get_values(finished, :connect_options) |> length() == 1
      connect = finished[:connect_options]
      assert connect[:timeout] == 5_000
      assert connect[:proxy] == {:http, "proxy.internal", 3128, []}
      assert connect[:transport_opts] == [verify: :verify_peer] ++ @strict_tls
    end

    test "SafeFetch: finished for its link, and a redirect to http:// is refused too" do
      alias KilnCMS.Test.CryptoTLSTrace, as: Trace

      Req.Test.stub(:strict_profile_hops, fn conn ->
        conn
        |> Plug.Conn.put_resp_header("location", "http://hooks.example.com/plain")
        |> Plug.Conn.send_resp(302, "")
      end)

      fetch = fn ->
        KilnCMS.SafeFetch.get("https://hooks.example.com/x",
          tls_link: :webhooks,
          max_redirects: 1,
          plug: {Req.Test, :strict_profile_hops}
        )
      end

      {_result, calls} = Trace.calls(fetch)
      assert :webhooks in Trace.links(calls, :req_finalize)

      strict!()
      assert {:error, refusal} = fetch.()
      assert refusal =~ "refuses plain http://"
    end

    test "WebDAV backups: after the destination config's req_options" do
      strict!()
      previous = Application.get_env(:kiln_cms, KilnCMS.Backups.Destination.Webdav, [])

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Backups.Destination.Webdav, previous)
      end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Backups.Destination.Webdav,
        Keyword.put(previous, :req_options,
          connect_options: [transport_opts: [versions: [:"tlsv1.2"]]]
        )
      )

      client = %KilnCMS.Backups.Destination.Webdav.Client{
        target: nil,
        username: "kiln",
        password: "secret",
        pinned: {93, 184, 216, 34}
      }

      options =
        KilnCMS.Backups.Destination.Webdav.Client.req_options(
          client,
          :put,
          "https://dav.example.com/x",
          [],
          ""
        )

      assert Keyword.take(options[:connect_options][:transport_opts], [
               :versions,
               :supported_groups
             ]) ==
               @strict_tls

      assert {:error, %{class: :permanent, message: message}} =
               KilnCMS.Backups.Destination.Webdav.Client.request(
                 client,
                 :put,
                 "http://dav.example.com/x"
               )

      assert message =~ "refuses plain http://"
    end

    test "S3: after the storage config's req_options, on backups only" do
      strict!()
      previous = Application.get_env(:kiln_cms, KilnCMS.Storage.S3, [])
      on_exit(fn -> Application.put_env(:kiln_cms, KilnCMS.Storage.S3, previous) end)

      Application.put_env(
        :kiln_cms,
        KilnCMS.Storage.S3,
        Keyword.put(previous, :req_options,
          connect_options: [transport_opts: [versions: [:"tlsv1.2"]]]
        )
      )

      client = KilnCMS.Storage.S3.ReqClient
      url = "https://s3.example.com/bucket/key"

      backups = client.build_options(:get, url, "", [], tls_link: :backups)

      assert Keyword.take(backups[:connect_options][:transport_opts], [
               :versions,
               :supported_groups
             ]) ==
               @strict_tls

      media = client.build_options(:get, url, "", [], [])
      assert media[:connect_options][:transport_opts] == [versions: [:"tlsv1.2"]]

      assert {:error, %{reason: {:refused, refusal}} = error} =
               client.request(:get, "http://s3.example.com/bucket/key", "", [],
                 tls_link: :backups
               )

      assert refusal =~ "refuses plain http://"

      assert %{class: :permanent, message: ^refusal} =
               KilnCMS.Backups.Destination.S3.Errors.transport(error)
    end

    test "S3 backups: a refused handshake is permanent and says why; a certificate alert is not" do
      errors = KilnCMS.Backups.Destination.S3.Errors
      refused = %{reason: {:tls_alert, {:handshake_failure, ~c"no shared group"}}}
      expired = %{reason: {:tls_alert, {:certificate_expired, ~c"expired"}}}

      assert %{class: :transient, message: "couldn't reach the store"} = errors.transport(refused)

      strict!()
      assert %{class: :permanent, message: message} = errors.transport(refused)
      assert message =~ "pq_required"
      assert %{class: :transient, message: "couldn't reach the store"} = errors.transport(expired)
    end
  end

  describe "the Postgres link" do
    test "DATABASE_URL's ssl= is folded into :ssl and taken out of the URL" do
      url = "ecto://u:p@db.example.com/kiln?ssl=true&timeout=1000"

      # `ssl=true` is Postgrex's system-CA shorthand: it keeps the CAs.
      config = TLS.repo_config([url: url, ssl: false], :pq_required)
      assert config[:ssl] == [cacerts: :public_key.cacerts_get()] ++ @strict_tls
      assert config[:url] == "ecto://u:p@db.example.com/kiln?timeout=1000"

      config =
        TLS.repo_config(
          [url: "ecto://u:p@db/kiln?ssl=true", ssl: [verify: :verify_peer]],
          :pq_required
        )

      assert config[:ssl] == [verify: :verify_peer] ++ @strict_tls
      assert config[:url] == "ecto://u:p@db/kiln"

      # `ssl=false` is the operator's own choice (a private network): kept,
      # and warned about at boot.
      config =
        TLS.repo_config(
          [url: "ecto://u:p@db/kiln?ssl=false", ssl: [verify: :verify_peer]],
          :pq_required
        )

      assert config[:ssl] == false
      assert config[:url] == "ecto://u:p@db/kiln"
    end

    test "configured TLS gets the profile; no URL and no TLS stay as they are" do
      assert TLS.repo_config([ssl: [verify: :verify_none]], :pq_required)[:ssl] ==
               [verify: :verify_none] ++ @strict_tls

      assert TLS.repo_config([ssl: true], :pq_required)[:ssl] ==
               [cacerts: :public_key.cacerts_get()] ++ @strict_tls

      assert TLS.repo_config([ssl: false], :pq_required)[:ssl] == false
    end

    test "an ssl= that is neither true nor false raises rather than running unencrypted" do
      for value <- ["TRUE", "1", "require"] do
        assert_raise ArgumentError, ~r/ssl= must be true or false/, fn ->
          TLS.repo_config([url: "ecto://u:p@db/kiln?ssl=#{value}"], :pq_required)
        end
      end
    end

    test "KilnCMS.Repo.init/2 applies it, after the config is final" do
      strict!()
      config = [url: "ecto://u:p@db.example.com/kiln?ssl=true", ssl: false]

      assert {:ok, config} = KilnCMS.Repo.init(:runtime, config)
      assert config[:ssl] == [cacerts: :public_key.cacerts_get()] ++ @strict_tls
      assert config[:url] == "ecto://u:p@db.example.com/kiln"
    end

    test "pq_preferred changes nothing, URL query included" do
      config = [url: "ecto://u:p@db/kiln?ssl=true", ssl: false]
      assert TLS.repo_config(config, :pq_preferred) == config
    end
  end

  # The live handshakes need this node to offer the hybrids. CI's OTP may be
  # built against an OpenSSL without ML-KEM; there, only the rest runs (and a
  # strict node would refuse to boot anyway).
  if Capabilities.post_quantum_key_exchange?(Capabilities.report()) do
    alias KilnCMS.Backups.Destination.Sftp
    alias KilnCMS.Backups.Destination.Sftp.Session
    alias KilnCMS.Test.SftpServer

    describe "a TLS 1.3 server offering only the hybrid" do
      test "the default and the strict client options both connect" do
        for profile <- [:pq_preferred, :pq_required] do
          port = tls_server([@hybrid_tls])
          assert {:ok, socket} = connect(port, profile)

          assert {:ok, [selected_group: @hybrid_tls]} =
                   :ssl.connection_information(socket, [:selected_group])

          :ssl.close(socket)
        end
      end
    end

    describe "a TLS 1.3 server offering only classical X25519" do
      test "the default connects; the strict profile is refused" do
        port = tls_server([:x25519])
        assert {:ok, socket} = connect(port, :pq_preferred)
        :ssl.close(socket)

        port = tls_server([:x25519])
        assert {:error, {:tls_alert, {alert, _description}}} = connect(port, :pq_required)
        assert alert in [:handshake_failure, :insufficient_security, :illegal_parameter]
      end
    end

    describe "a TLS 1.2 server" do
      test "the default connects; the strict profile is refused" do
        port = tls_server([], [:"tlsv1.2"])
        assert {:ok, socket} = connect(port, :pq_preferred)
        :ssl.close(socket)

        port = tls_server([], [:"tlsv1.2"])

        assert {:error, {:tls_alert, {:protocol_version, _description}}} =
                 connect(port, :pq_required)
      end
    end

    describe "an SSH server" do
      setup do
        previous = Application.get_env(:kiln_cms, Sftp, [])
        Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
        on_exit(fn -> Application.put_env(:kiln_cms, Sftp, previous) end)
        :ok
      end

      test "offering the hybrid: both profiles get its host key" do
        server = SftpServer.start!(kex: [@hybrid_ssh])
        on_exit(fn -> SftpServer.stop(server) end)

        assert {:ok, _offered} = Session.scan(target(server), nil, timeout: 5_000)
        strict!()
        assert {:ok, _offered} = Session.scan(target(server), nil, timeout: 5_000)
      end

      test "offering only classical: the default connects; strict is refused, pointing at the check" do
        server = SftpServer.start!(kex: [:"curve25519-sha256"])
        on_exit(fn -> SftpServer.stop(server) end)

        assert {:ok, _offered} = Session.scan(target(server), nil, timeout: 5_000)

        strict!()
        assert {:error, {:permanent, message}} = Session.scan(target(server), nil, timeout: 5_000)
        assert message =~ "pq_required"
        assert message =~ "mix kiln.crypto.check"
      end

      test "matching a fingerprint against a classical server under strict says why" do
        server = SftpServer.start!(kex: [:"curve25519-sha256"])
        on_exit(fn -> SftpServer.stop(server) end)

        config = %Kiln.BackupDestination.Config{
          kind: "sftp",
          settings: %{
            "host" => "127.0.0.1",
            "port" => server.port,
            "username" => "kiln",
            "path" => "/backups"
          }
        }

        fingerprint = "SHA256:" <> Base.encode64(:crypto.strong_rand_bytes(32), padding: false)

        assert {:error, :no_match} = Sftp.match(config, fingerprint, timeout: 5_000)

        strict!()
        assert {:error, {:permanent, message}} = Sftp.match(config, fingerprint, timeout: 5_000)
        assert message =~ "pq_required"
      end
    end

    defp connect(port, profile) do
      options =
        TLS.client_opts(:webhooks, [verify: :verify_none, active: false], profile)

      :ssl.connect(~c"127.0.0.1", port, [:binary | options], 5_000)
    end

    defp target(server) do
      {:ok, target} =
        Sftp.Target.parse(%{
          "host" => "127.0.0.1",
          "port" => server.port,
          "username" => "kiln",
          "path" => "/backups"
        })

      target
    end

    # A TLS listener for one connection, offering `groups` over `versions`.
    # P-256 signed with SHA-256: pkix_test_data's defaults may pick a curve, or
    # sign with SHA-1, that TLS 1.3 refuses whatever the groups.
    defp tls_server(groups, versions \\ [:"tlsv1.3"]) do
      key = [key: {:namedCurve, :secp256r1}, digest: :sha256]
      chain = %{root: key, intermediates: [], peer: key}
      data = :public_key.pkix_test_data(%{server_chain: chain, client_chain: chain})

      # `supported_groups` is a TLS 1.3 option; a 1.2-only server is left its
      # default curves.
      groups = if :"tlsv1.3" in versions, do: [supported_groups: groups], else: []

      options = [:binary, active: false, versions: versions] ++ groups ++ data[:server_config]

      {:ok, listen} = :ssl.listen(0, options)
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
  end

  describe "at boot" do
    test "pq_required refuses a runtime without the hybrids" do
      caps = Capabilities.report()

      assert Strict.check_boot!(%{caps | tls_groups: [@hybrid_tls | caps.tls_groups]} |> full()) ==
               :ok

      for missing <- [
            %{caps | kems: []},
            %{caps | tls_groups: [:x25519]},
            %{caps | ssh_kex: [:"curve25519-sha256"]}
          ] do
        error = assert_raise RuntimeError, fn -> Strict.check_boot!(missing) end
        assert error.message =~ "KILN_CRYPTO_PROFILE=pq_required"
        assert error.message =~ "OpenSSL 3.5"
      end
    end

    test "names unencrypted Postgres and SMTP, and direct delivery, as gaps" do
      smtp = [adapter: Swoosh.Adapters.SMTP, tls: :always]

      assert Strict.gaps([ssl: [verify: :verify_peer]], smtp) == []

      assert [database] = Strict.gaps([ssl: false], smtp)
      assert database =~ "Postgres connection is not encrypted"

      assert [mail] = Strict.gaps([ssl: []], Keyword.put(smtp, :tls, :never))
      assert mail =~ "SMTP_TLS=false"

      assert [direct] = Strict.gaps([ssl: []], adapter: KilnCMS.Mailer.DirectMX)
      assert direct =~ "MAIL_MODE=direct"
    end
  end

  # Capabilities as a runtime with all three hybrids reports them.
  defp full(caps),
    do: %{
      caps
      | kems: Enum.uniq([:mlkem768 | caps.kems]),
        ssh_kex: Enum.uniq([@hybrid_ssh | caps.ssh_kex])
    }
end
