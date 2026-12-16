defmodule KilnCMS.Crypto.TLSTest do
  @moduledoc """
  `KilnCMS.Crypto.TLS` (#3821): what the default profile returns, and that
  every call site that builds client TLS or SSH options goes through it, with
  the right link. The runtime config's two call sites (Postgres and the SMTP
  relay) are pinned in `KilnCMS.Config.RuntimeEnvFlagsTest`, which evaluates
  `config/runtime.exs` as a release does.
  """
  # Not async: the call trace is VM-global, and the SFTP probe reads the
  # app-wide private-hosts list.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Backups.Destination.Sftp
  alias KilnCMS.Backups.Destination.Sftp.Session
  alias KilnCMS.Backups.Destination.Webdav
  alias KilnCMS.Crypto.TLS
  alias KilnCMS.Test.CryptoTLSTrace, as: Trace
  alias KilnCMS.Test.SftpServer

  @base [verify: :verify_peer, depth: 3]

  describe "the default profile" do
    test "is pq_preferred, and returns the options it was given for every link" do
      assert TLS.profile() == :pq_preferred

      for link <- TLS.links() do
        assert TLS.client_opts(link, @base) == @base
        assert TLS.client_opts(link) == []
        assert TLS.ssh_opts(link, user: ~c"kiln") == [user: ~c"kiln"]
        assert TLS.req_transport(link, "https://example.com/x") == []
        assert TLS.req_transport(link, "http://example.com/x") == []
      end
    end

    test "SSH options merge preferred_algorithms one class at a time" do
      # So a strict profile that sets `kex` can't drop the host key types the
      # SFTP session trusts.
      base = [user: ~c"kiln", preferred_algorithms: [kex: [:a], public_key: [:"ssh-ed25519"]]]

      assert TLS.merge_ssh(base, preferred_algorithms: [kex: [:hybrid]]) ==
               [
                 user: ~c"kiln",
                 preferred_algorithms: [public_key: [:"ssh-ed25519"], kex: [:hybrid]]
               ]

      assert TLS.merge_ssh(base, user: ~c"other")[:user] == ~c"other"
    end

    test "refuses a link it doesn't know, so a typo can't pass unrestricted" do
      # Each link through `unknown/1`: written directly, the type checker
      # rejects it at compile time, which is the point, but this tests the
      # runtime guard.
      assert_raise FunctionClauseError, fn -> TLS.client_opts(unknown(:databse), @base) end
      assert_raise FunctionClauseError, fn -> TLS.ssh_opts(unknown(:backup), []) end

      assert_raise FunctionClauseError, fn ->
        TLS.req_transport(unknown(:hooks), "https://x.test")
      end
    end
  end

  # A value the type checker can't narrow (`Process.get/2` is dynamic).
  defp unknown(link), do: Process.get({__MODULE__, :never_set}, link)

  describe "every call site goes through it" do
    test "SafeFetch: a pinned HTTPS request, as a third party unless the caller says" do
      ip = {93, 184, 216, 34}

      {_target, calls} =
        Trace.calls(fn -> KilnCMS.SafeFetch.connect_target("https://example.com/x", ip) end)

      assert Trace.links(calls, :client_opts) == [:third_party]

      {_target, calls} =
        Trace.calls(fn ->
          KilnCMS.SafeFetch.connect_target("https://example.com/x", ip, 5_000, :backups)
        end)

      assert Trace.links(calls, :client_opts) == [:backups]
    end

    test "SafeFetch: an unpinned request" do
      {target, calls} =
        Trace.calls(fn -> KilnCMS.SafeFetch.connect_target("https://example.com/x", nil) end)

      assert Trace.links(calls, :req_transport) == [:third_party]
      assert target[:connect_options] == [timeout: 5_000]
    end

    test "webhook deliveries, as :webhooks" do
      Req.Test.stub(KilnCMS.Webhooks, &Plug.Conn.send_resp(&1, 200, "{}"))

      admin =
        Ash.Seed.seed!(KilnCMS.Accounts.User, %{
          email: "tls-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      KilnCMS.CMS.create_webhook_endpoint!(%{url: "https://example.test/hook"}, actor: admin)

      {_result, calls} =
        Trace.calls(fn ->
          KilnCMS.Webhooks.dispatch("page.published", %{"title" => "Hello"})
          Oban.drain_queue(queue: :webhooks)
        end)

      links = Trace.links(calls, :req_transport) ++ Trace.links(calls, :client_opts)
      assert links != []
      assert Enum.all?(links, &(&1 == :webhooks))
    end

    test "WebDAV backups, as :backups" do
      client = %Webdav.Client{
        target: nil,
        username: "kiln",
        password: "secret",
        pinned: {93, 184, 216, 34}
      }

      {_options, calls} =
        Trace.calls(fn ->
          Webdav.Client.req_options(client, :put, "https://dav.example.com/kiln/x", [], "")
        end)

      assert Trace.links(calls, :client_opts) == [:backups]
    end

    test "S3: the operator's media as :storage, a site's store as :storage_site, a backup destination as :backups" do
      url = "https://s3.example.com/bucket/key"
      pinned = [pinned: true, pinned_address: {93, 184, 216, 34}]
      client = KilnCMS.Storage.S3.ReqClient

      {_options, calls} = Trace.calls(fn -> client.build_options(:get, url, "", [], []) end)
      assert Trace.links(calls, :req_transport) == [:storage]

      {_options, calls} = Trace.calls(fn -> client.build_options(:get, url, "", [], pinned) end)
      assert Trace.links(calls, :client_opts) == [:storage]

      {_options, calls} =
        Trace.calls(fn ->
          client.build_options(:get, url, "", [], [{:tls_link, :backups} | pinned])
        end)

      assert Trace.links(calls, :client_opts) == [:backups]

      {_options, calls} =
        Trace.calls(fn ->
          client.build_options(:get, url, "", [], [{:site_storage, true} | pinned])
        end)

      assert Trace.links(calls, :client_opts) == [:storage_site]

      assert_raise FunctionClauseError, fn ->
        client.build_options(:get, url, "", [], [{:tls_link, :backup} | pinned])
      end
    end

    test "a site's own SMTP relay, as :mail_site, on STARTTLS and implicit TLS" do
      {_options, calls} =
        Trace.calls(fn ->
          KilnCMS.Mail.SiteRelay.security(:starttls, "smtp.example.com")
          KilnCMS.Mail.SiteRelay.security(:tls, "smtp.example.com")
        end)

      # STARTTLS: tls_options. Implicit TLS: tls_options and sockopts.
      assert Trace.links(calls, :client_opts) == [:mail_site, :mail_site, :mail_site]
    end

    test "direct delivery to each recipient's server, as :mail_direct" do
      {config, calls} =
        Trace.calls(fn -> KilnCMS.Mailer.DirectMX.smtp_config("example.com", nil, []) end)

      assert Trace.links(calls, :client_opts) == [:mail_direct]
      assert config[:tls_options][:verify] == :verify_none
    end

    test "SFTP backups, as :backups" do
      previous = Application.get_env(:kiln_cms, Sftp, [])
      Application.put_env(:kiln_cms, Sftp, Keyword.put(previous, :private_hosts, ["127.0.0.1"]))
      server = SftpServer.start!()

      on_exit(fn ->
        Application.put_env(:kiln_cms, Sftp, previous)
        SftpServer.stop(server)
      end)

      {:ok, target} =
        Sftp.Target.parse(%{
          "host" => "127.0.0.1",
          "port" => server.port,
          "username" => "kiln",
          "path" => "/backups"
        })

      {result, calls} = Trace.calls(fn -> Session.scan(target, nil, timeout: 5_000) end)

      assert {:ok, _offered} = result
      assert Trace.links(calls, :ssh_opts) == [:backups]
    end
  end

  describe "no new call site skips it" do
    # The tests above prove each known call site calls the module. This one
    # catches a new one that builds TLS or SSH options and never does: add it
    # to the module's table and a test above, or, if it must bypass the
    # profile, to the module's "What does not pass through here" and to this
    # list.
    @option_builders ~r/verify: :verify_peer|verify: :verify_none|:ssh\.connect\(|tls_options:|transport_opts:|supported_groups:|:ssl\.connect\(|^\s*ssl:/m

    @known %{
      "config/runtime/prod/database.exs" => :database,
      "config/runtime/prod/mailer.exs" => :mail,
      "lib/kiln_cms/backups/destination/sftp/session.ex" => :backups,
      "lib/kiln_cms/mail/site_relay.ex" => :mail_site,
      "lib/kiln_cms/mailer/direct_mx.ex" => :mail_direct,
      "lib/kiln_cms/safe_fetch.ex" => :third_party,
      # The probes offer only the hybrid, on purpose.
      "lib/kiln_cms/crypto/check.ex" => :bypass,
      # Reads the Repo's `ssl:` (already through the module) to set libpq's
      # `sslmode` for pg_dump; libpq negotiates TLS itself.
      "lib/kiln_cms/backups/pg_url.ex" => :bypass
    }

    test "every file that builds TLS or SSH options is a known call site" do
      found =
        for path <- Path.wildcard("{lib,config}/**/*.{ex,exs}"),
            path != "lib/kiln_cms/crypto/tls.ex",
            File.read!(path) =~ @option_builders,
            do: path

      assert Enum.sort(found) == Enum.sort(Map.keys(@known))

      for {path, link} <- @known, link != :bypass do
        assert File.read!(path) =~ "KilnCMS.Crypto.TLS",
               "#{path} builds TLS or SSH options without KilnCMS.Crypto.TLS"
      end
    end
  end
end
