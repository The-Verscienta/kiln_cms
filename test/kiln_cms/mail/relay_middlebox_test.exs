defmodule KilnCMS.Mail.RelayMiddleboxTest do
  @moduledoc """
  Mail through an SMTP relay that leaves out TLS 1.3's middlebox-compatibility
  message, as GnuTLS-built Exim does (#4053). Before the fix every send
  through such a relay failed with `:tls_failed`, on the operator's relay
  (`config/runtime/prod/mailer.exs`) and on a site's own
  (`KilnCMS.Mail.SiteRelay`).

  Two kinds of test:

    * **The options, exactly.** For each crypto profile, the whole option list
      of each path. `middlebox_comp_mode: false` is the one addition: the TLS
      version, the certificate check and the key exchange groups are what they
      were.
    * **The handshake.** The real option lists against a local server that
      skips the message (`KilnCMS.Test.NoMiddleboxTLSServer`), with a control
      that the same list without the flag fails, so the server is known to
      behave like the relay in the report. Then that the flag loosens nothing:
      an untrusted certificate, a certificate for another name and a server
      without the hybrid group are refused as before.

  No connection leaves the machine.

  The handshake tests are tagged `:no_middlebox_server`, and the `pq_required`
  ones `:no_middlebox_hybrid`. `test/test_helper.exs` excludes them, and says
  so, where the machine has no `openssl` that can play the relay; CI's
  `ml_kem` job runs them all and fails if it can't.
  """
  # Not async: the profile is app env, the config is read from the process
  # environment.
  use ExUnit.Case, async: false

  alias KilnCMS.Mail.SiteRelay
  alias KilnCMS.Test.NoMiddleboxTLSServer, as: Server

  @moduletag capture_log: true

  @mailer Path.expand("../../../config/runtime/prod/mailer.exs", __DIR__)
  @env ~w(MAIL_MODE SMTP_HOST SMTP_PORT SMTP_TLS SMTP_TLS_VERIFY SMTP_USERNAME SMTP_PASSWORD
          KILN_CRYPTO_PROFILE MAIL_FROM_EMAIL MAIL_FROM_NAME)

  @host "smtp.example.com"
  @strict_tls [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]

  setup do
    saved_env = Map.new(@env, &{&1, System.get_env(&1)})
    saved_profile = Application.get_env(:kiln_cms, KilnCMS.Crypto.TLS)

    on_exit(fn ->
      Enum.each(saved_env, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)

      if saved_profile,
        do: Application.put_env(:kiln_cms, KilnCMS.Crypto.TLS, saved_profile),
        else: Application.delete_env(:kiln_cms, KilnCMS.Crypto.TLS)
    end)

    Enum.each(@env, &System.delete_env/1)
    :ok
  end

  # The operator's relay options, as the release's config builds them.
  defp operator(profile, vars \\ %{}) do
    env = %{"MAIL_MODE" => "smtp", "SMTP_HOST" => @host, "KILN_CRYPTO_PROFILE" => profile}
    Enum.each(Map.merge(env, vars), fn {var, value} -> System.put_env(var, value) end)

    @mailer
    |> Config.Reader.read!(env: :prod)
    |> get_in([:kiln_cms, KilnCMS.Mailer, :tls_options])
  end

  defp site(profile, security, host \\ @host) do
    Application.put_env(:kiln_cms, KilnCMS.Crypto.TLS, profile: profile)
    SiteRelay.security(security, host)
  end

  describe "the operator's relay options" do
    test "pq_preferred, verified: the certificate check as before, plus the flag" do
      assert operator("pq_preferred") == [
               verify: :verify_peer,
               cacertfile: CAStore.file_path(),
               server_name_indication: ~c"smtp.example.com",
               depth: 3,
               middlebox_comp_mode: false
             ]
    end

    test "pq_preferred, SMTP_TLS_VERIFY=false: verify_none as before, plus the flag" do
      assert operator("pq_preferred", %{"SMTP_TLS_VERIFY" => "false"}) ==
               [verify: :verify_none, middlebox_comp_mode: false]
    end

    test "pq_required: TLS 1.3 and the one hybrid group over either, unchanged" do
      assert operator("pq_required") ==
               [
                 verify: :verify_peer,
                 cacertfile: CAStore.file_path(),
                 server_name_indication: ~c"smtp.example.com",
                 depth: 3,
                 middlebox_comp_mode: false
               ] ++ @strict_tls

      assert operator("pq_required", %{"SMTP_TLS_VERIFY" => "false"}) ==
               [verify: :verify_none, middlebox_comp_mode: false] ++ @strict_tls
    end

    test "the profile never sets the flag itself, so it can't be lost to a merge" do
      for link <- KilnCMS.Crypto.TLS.links(), profile <- [:pq_preferred, :pq_required] do
        refute Keyword.has_key?(
                 KilnCMS.Crypto.TLS.client_opts(link, [], profile),
                 :middlebox_comp_mode
               )
      end
    end
  end

  describe "a site's own relay options" do
    for profile <- [:pq_preferred, :pq_required] do
      test "#{profile}: STARTTLS and implicit TLS carry the flag and nothing else new" do
        profile = unquote(profile)
        strict = strict(profile)
        starttls = site(profile, :starttls)
        implicit = site(profile, :tls)

        for options <- [starttls[:tls_options], implicit[:tls_options], implicit[:sockopts]] do
          # The match function is a closure, compared apart from the rest.
          {hostname_check, rest} = Keyword.pop!(options, :customize_hostname_check)
          assert [match_fun: match] = hostname_check
          assert is_function(match, 2)

          assert rest ==
                   [
                     verify: :verify_peer,
                     cacertfile: CAStore.file_path(),
                     depth: 3,
                     middlebox_comp_mode: false,
                     server_name_indication: ~c"smtp.example.com"
                   ] ++ strict
        end

        # STARTTLS upgrades through tls_options, so its socket takes none.
        assert starttls[:sockopts] == []
      end
    end

    test "an address typed as the host gets no SNI, and still the flag" do
      options = site(:pq_preferred, :starttls, "203.0.113.7")[:tls_options]
      refute Keyword.has_key?(options, :server_name_indication)
      assert options[:middlebox_comp_mode] == false
      assert options[:verify] == :verify_peer
    end
  end

  describe "the handshake with a relay that skips the middlebox message" do
    @describetag :no_middlebox_server

    test "the operator's relay options open a TLS 1.3 session, certificate verified" do
      server = Server.start!()

      assert {:ok, :"tlsv1.3"} =
               "pq_preferred" |> operator() |> trust(server) |> upgrade(server.port)
    end

    test "so do they with SMTP_TLS_VERIFY=false" do
      server = Server.start!()

      assert {:ok, :"tlsv1.3"} =
               "pq_preferred"
               |> operator(%{"SMTP_TLS_VERIFY" => "false"})
               |> upgrade(server.port)
    end

    test "a site's relay options open one on STARTTLS and on implicit TLS" do
      server = Server.start!()
      starttls = site(:pq_preferred, :starttls)[:tls_options]
      implicit = site(:pq_preferred, :tls)[:sockopts]

      assert {:ok, :"tlsv1.3"} = starttls |> trust(server) |> upgrade(server.port)
      assert {:ok, :"tlsv1.3"} = implicit |> trust(server) |> connect(server.port)
    end

    # The control: without it, a server that sent the message after all would
    # pass every test above.
    test "the same options without the flag fail as in the report" do
      server = Server.start!()

      for options <- [operator("pq_preferred"), site(:pq_preferred, :starttls)[:tls_options]] do
        options = options |> Keyword.delete(:middlebox_comp_mode) |> trust(server)

        assert {:error, {:tls_alert, {:unexpected_message, description}}} =
                 upgrade(options, server.port)

        assert to_string(description) =~ "middlebox_assert"
      end
    end

    test "a relay that does send the message still works" do
      server = Server.start!(middlebox: true)

      assert {:ok, :"tlsv1.3"} =
               "pq_preferred" |> operator() |> trust(server) |> upgrade(server.port)

      assert {:ok, :"tlsv1.3"} =
               site(:pq_preferred, :starttls)[:tls_options]
               |> trust(server)
               |> upgrade(server.port)
    end
  end

  describe "the flag loosens nothing" do
    @describetag :no_middlebox_server

    # The options untouched: CAStore's bundle doesn't hold the test CA.
    test "a certificate from an unknown CA is refused on both paths" do
      server = Server.start!()

      for options <- [
            operator("pq_preferred"),
            site(:pq_preferred, :starttls)[:tls_options],
            site(:pq_preferred, :tls)[:sockopts]
          ] do
        assert {:error, {:tls_alert, {:unknown_ca, _description}}} = upgrade(options, server.port)
      end
    end

    test "a certificate for another name is refused on both paths" do
      server = Server.start!()

      operator = operator("pq_preferred", %{"SMTP_HOST" => "other.example.com"})
      site = site(:pq_preferred, :starttls, "other.example.com")[:tls_options]

      for options <- [operator, site] do
        assert {:error, {:tls_alert, {:bad_certificate, description}}} =
                 options |> trust(server) |> upgrade(server.port)

        assert to_string(description) =~ "hostname_check_failed"
      end
    end
  end

  describe "pq_required with a relay that skips the middlebox message" do
    @describetag :no_middlebox_hybrid

    test "both paths open a session with a relay that offers the hybrid" do
      server = Server.start!(groups: ["X25519MLKEM768"])

      assert {:ok, :"tlsv1.3"} =
               "pq_required" |> operator() |> trust(server) |> upgrade(server.port)

      assert {:ok, :"tlsv1.3"} =
               site(:pq_required, :starttls)[:tls_options]
               |> trust(server)
               |> upgrade(server.port)

      assert {:ok, :"tlsv1.3"} =
               site(:pq_required, :tls)[:sockopts] |> trust(server) |> connect(server.port)
    end

    test "both paths still refuse a relay with only classical key exchange" do
      server = Server.start!(groups: ["X25519", "P-256"])

      for options <- [operator("pq_required"), site(:pq_required, :starttls)[:tls_options]] do
        assert {:error, {:tls_alert, {:handshake_failure, _description}}} =
                 options |> trust(server) |> upgrade(server.port)
      end
    end

    test "without the flag the hybrid handshake fails too" do
      server = Server.start!(groups: ["X25519MLKEM768"])

      options =
        "pq_required" |> operator() |> Keyword.delete(:middlebox_comp_mode) |> trust(server)

      assert {:error, {:tls_alert, {:unexpected_message, _description}}} =
               upgrade(options, server.port)
    end
  end

  defp strict(:pq_required), do: @strict_tls
  defp strict(:pq_preferred), do: []

  # The one change the handshake tests make to an option list: trust the test
  # server's CA in place of CAStore's bundle. Everything else is as built.
  defp trust(options, %{cacerts: cacerts}) do
    assert Keyword.has_key?(options, :cacertfile)
    options |> Keyword.delete(:cacertfile) |> Keyword.put(:cacerts, cacerts)
  end

  # STARTTLS's way in: a plain socket, upgraded (gen_smtp's `ssl:connect/3`).
  defp upgrade(options, port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 5_000)
    socket |> :ssl.connect(options, 5_000) |> version()
  end

  # Implicit TLS's way in: the options are the socket's (`ssl:connect/4`).
  defp connect(options, port) do
    ~c"127.0.0.1"
    |> :ssl.connect(port, [:binary, active: false] ++ options, 5_000)
    |> version()
  end

  defp version({:ok, socket}) do
    {:ok, [protocol: version]} = :ssl.connection_information(socket, [:protocol])
    :ok = :ssl.close(socket)
    {:ok, version}
  end

  defp version(error), do: error
end
