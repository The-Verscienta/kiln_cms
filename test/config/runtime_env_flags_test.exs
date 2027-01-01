defmodule KilnCMS.Config.RuntimeEnvFlagsTest do
  @moduledoc """
  Pins how `config/runtime.exs` reads its boolean environment variables (#607),
  and in particular that `DATABASE_SSL=True` encrypts the Postgres connection
  (#606).

  `KilnCMS.Config.EnvTest` covers the parser in isolation; these evaluate the
  real config file, so they also catch a call site that stops using the parser —
  which is exactly how the original defect arose. The `DATABASE_SSL` case is not
  a spelling nicety: matching the raw value sent `True` to `false`, so an
  operator explicitly asking for TLS got credentials and every query in the
  clear, with no warning and no boot failure.

  This file absorbed the former `runtime_audit_flag_test.exs` (#605), which
  covered `KILN_AUDIT_ANCHOR_EVERY_WRITE` alone with its own copy of this
  harness. Everything unique to it — the `:test`-env skip, `:not_written` being
  distinct from a written `false`, and the warning reaching stderr through the
  real config path — is in the `KILN_AUDIT_ANCHOR_EVERY_WRITE` block below.
  """
  use ExUnit.Case, async: false

  import ExUnit.CaptureIO

  @runtime Path.expand("../../config/runtime.exs", __DIR__)

  # runtime.exs's :prod branch reads these and raises without them.
  @prod_env %{
    "DATABASE_URL" => "ecto://u:p@localhost/db",
    "SECRET_KEY_BASE" => String.duplicate("x", 64),
    "TOKEN_SIGNING_SECRET" => String.duplicate("y", 64)
  }

  # Every var these tests touch, so each case starts from a known-clean slate
  # rather than inheriting the developer's shell or a previous case — and, just
  # as importantly, so the suite that runs after them does too. The file this
  # replaced set @prod_env and never restored it.
  #
  # The last five are listed for a reason specific to the `:config_warnings`
  # cases (#634): those assert the collected list is EXACTLY empty, and every
  # variable runtime.exs reads through `Env` under `:prod` can add an entry. A
  # developer with `OEMBED_ENABLED=enabled` exported would otherwise get a red
  # suite with an assertion message naming DATABASE_SSL.
  #
  # KILN_UPDATE_REPO/RELEASES_URL/FEED_URL/PIN_PATH are listed although no case sets
  # them: they write into the *same* `Kiln.Updates` keyword the update-check
  # cases assert on, and `Config` deep-merges — so a fork maintainer, whom
  # docs/environment-variables.md instructs to set KILN_UPDATE_REPO, would
  # otherwise get a red suite for a reason unrelated to what is asserted.
  @vars ~w(
            KILN_CRYPTO_PROFILE KILN_PUSH_PAYLOAD KILN_WORKFLOW_MAIL_CONTENTS OIDC_ID_TOKEN_ALG
            CLAMAV_HOST CLAMAV_SOCKET CLAMAV_PORT CLAMAV_TIMEOUT_MS
            DATABASE_SSL DATABASE_SSL_CACERTFILE ECTO_IPV6 PHX_SERVER
            VISUAL_EDITING_ENABLED KILN_UPDATE_CHECK KILN_ANALYTICS_REFERRERS
            KILN_ANALYTICS_LOW_COUNT_THRESHOLD
            KILN_AUDIT_ANCHORS_ENABLED KILN_AUDIT_ANCHOR_EVERY_WRITE
            KILN_UPDATE_REPO KILN_UPDATE_RELEASES_URL KILN_UPDATE_FEED_URL KILN_PIN_PATH
            KILN_PLUGIN_HEALTH_CHECK KILN_SECURITY_NOTICES_URL KILN_PLUGIN_STALE_MONTHS
            MAIL_MODE SMTP_HOST SMTP_TLS SMTP_TLS_VERIFY S3_BUCKET
            KILN_PROVENANCE_ENABLED TENANT_STRICT_HOST API_DOCS_ENABLED
            GRAPHQL_INTROSPECTION_ENABLED KILN_API_REJECT_INVALID_BEARER
            BACKUP_ENABLED OEMBED_ENABLED BACKUP_MEDIA_PART_MB BACKUP_MEDIA_EXCLUDE
            BACKUP_LOCK_WAIT_SECONDS BACKUP_RCLONE_REMOTE_PRUNE
            BACKUP_DIR BACKUP_RCLONE_REMOTE BACKUP_DATABASE_URL BACKUP_FREE_SPACE_CHECK
            BACKUP_LOCAL_DESTINATION_ROOTS BACKUP_BEFORE_MIGRATE
            BACKUP_BEFORE_MIGRATE_REUSE_MINUTES BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES
            BACKUP_BEFORE_ALLOW_FAILURE BACKUP_BEFORE_EMPTY_TRASH
            BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES BACKUP_BEFORE_DELETE_FORM
            BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES
            BACKUP_ENCRYPTION_RECIPIENT BACKUP_ENCRYPTION_RECIPIENT_FILE
            BACKUP_ENCRYPTION_KEY BACKUP_ENCRYPTION_KEY_FILE
            BACKUP_S3_PRIVATE_HOSTS BACKUP_SFTP_PRIVATE_HOSTS BACKUP_WEBDAV_PRIVATE_HOSTS
            KILN_READING_TIME_WPM BACKUP_KEEP_DAYS BACKUP_STALE_AFTER_HOURS
            KILN_EXPERIMENTS_STICKY_DAYS REQUIRE_AV_METADATA_STRIP
            BRAND_PRIMARY_COLOR ASK_RERANK SEARCH_CHUNK_LONG_DOCUMENTS
            SEARCH_RERANK_MODE ASK_RERANK_MODE ASK_RERANK_SCOPE ASK_RERANK_PIN
            SEARCH_SEMANTIC_MAX_DISTANCE SEARCH_SEMANTIC_FLOOR_LEGS
            SEARCH_KEYWORD_ANY_IDF_COVERAGE SEARCH_TERM_GATE SEARCH_TERM_GATE_MIN_SHARE
            KILN_DEMO_RESET KILN_DEMO_RESET_CRON KILN_DEMO_GOLDEN_PATH
            KILN_FEDERATION_ENABLED
            KILN_ANONYMOUS_MAIL_SITE_HOURLY KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY
            KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY KILN_SIGN_IN_INSTANCE_CHALLENGE
            CHALLENGE_API_SIGN_IN
            BREACHED_PASSWORD_CHECK BREACHED_PASSWORD_POLICY
            KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT KILN_BOT_BUDGET_AI_CRAWLER_PERCENT
            KILN_BOT_BUDGET_DECLARED_BOT_PERCENT KILN_BOT_BUDGET_EMPTY_UA_PERCENT
            KILN_CRAWLER_VERIFICATION KILN_CRAWLER_RANGES KILN_CRAWLER_RANGES_CRON
            KILN_PRIVATE_ARGS_SCRUB_CRON KILN_FORM_RETENTION_CRON KILN_REGISTRATION_EXPIRY_CRON
            KILN_BILLING_WEBHOOK_PURGE_CRON KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS
            KILN_BILLING_RECONCILE_CRON KILN_MEDIA_DERIVE_SWEEP_CRON KILN_FORM_FILE_SWEEP_CRON
            KILN_DOCUMENT_EVENT_PRUNE_CRON KILN_DOCUMENT_EVENT_RETENTION_DAYS
            KILN_ADMIN_ALLOWLIST_LAPSE_CRON
            KILN_MEDIA_ROOT MEDIA_DIR S3_PUBLIC_BASE_URL
            PORT POOL_SIZE SMTP_PORT S3_ENDPOINT_HOST S3_ENDPOINT_SCHEME S3_ENDPOINT_PORT
            AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY
            KILN_IMAGE_TRANSFORM_KEY KILN_IMAGE_TRANSFORM_UNSIGNED
            KILN_IMAGE_TRANSFORM_AUTO_AVIF
            KILN_METRICS_ENABLED KILN_METRICS_PORT KILN_METRICS_BIND KILN_METRICS_TOKEN
            OTEL_EXPORTER_OTLP_ENDPOINT OTEL_EXPORTER_OTLP_PROTOCOL OTEL_SERVICE_NAME
            PUBLIC_BASE_URL PHX_HOST TENANT_BASE_HOST
            TRUSTED_PROXIES TRUSTED_PROXY_HEADER
            RENDER_EXTERNAL_HOSTNAME RAILWAY_PUBLIC_DOMAIN FLY_APP_NAME
          ) ++ Map.keys(@prod_env)

  setup do
    saved = Map.new(@vars, &{&1, System.get_env(&1)})

    on_exit(fn ->
      Enum.each(saved, fn
        {var, nil} -> System.delete_env(var)
        {var, value} -> System.put_env(var, value)
      end)
    end)

    :ok
  end

  # Evaluate runtime.exs the way a release does; return the resulting config.
  # Warnings from deliberately unrecognized values are captured, not printed.
  defp eval(vars, env \\ :prod), do: elem(eval_io(vars, env), 0)

  # As `eval/2`, but also returns whatever runtime.exs wrote to stderr — the
  # only observable difference between "kept the default because unset" and
  # "kept the default because the value made no sense".
  defp eval_io(vars, env) do
    # Clear first, so each evaluation sees exactly `vars` and nothing else. The
    # setup block restores the developer's shell afterwards, but during a case
    # an exported `DATABASE_SSL=require` would otherwise add its own warning to
    # the captured stderr that another case's assertion reads.
    Enum.each(@vars, &System.delete_env/1)
    Enum.each(@prod_env, fn {k, v} -> System.put_env(k, v) end)

    Enum.each(vars, fn
      {var, nil} -> System.delete_env(var)
      {var, value} -> System.put_env(var, value)
    end)

    parent = self()

    stderr =
      capture_io(:stderr, fn ->
        send(parent, {:config, Config.Reader.read!(@runtime, env: env)})
      end)

    receive do
      {:config, config} -> {config, stderr}
    after
      0 -> flunk("runtime.exs did not evaluate")
    end
  end

  defp repo_ssl(value) do
    %{"DATABASE_SSL" => value} |> eval() |> get_in([:kiln_cms, KilnCMS.Repo, :ssl])
  end

  # TLS is on when `:ssl` carries its options (a keyword list), off when `false`.
  defp encrypts?(value) do
    ssl = repo_ssl(value)
    is_list(ssl) and ssl != []
  end

  describe "image transforms" do
    defp transforms(vars), do: vars |> eval() |> get_in([:kiln_cms, :image_transforms])

    test "unset leaves every default in place" do
      assert transforms(%{}) in [nil, []]
    end

    test "a 32-character key becomes the signing key" do
      key = String.duplicate("k", 32)
      assert transforms(%{"KILN_IMAGE_TRANSFORM_KEY" => key})[:signing_key] == key
    end

    test "a blank key is the same as none" do
      assert transforms(%{"KILN_IMAGE_TRANSFORM_KEY" => ""})[:signing_key] == nil
    end

    test "a short key refuses to boot rather than sign with something guessable" do
      assert_raise RuntimeError, ~r/at least 32 characters/, fn ->
        eval(%{"KILN_IMAGE_TRANSFORM_KEY" => "short"})
      end
    end

    test "unsigned URLs and auto-AVIF are on/off flags" do
      config =
        transforms(%{
          "KILN_IMAGE_TRANSFORM_UNSIGNED" => "false",
          "KILN_IMAGE_TRANSFORM_AUTO_AVIF" => "on"
        })

      assert config[:allow_unsigned] == false
      assert config[:auto_avif] == true
    end
  end

  # The test config compiles SSO in, so the fragment reads the variable.
  describe "OIDC_ID_TOKEN_ALG (#4002)" do
    defp id_token_alg(value) do
      %{"OIDC_ID_TOKEN_ALG" => value} |> eval() |> get_in([:kiln_cms, :sso_oidc, :id_token_alg])
    end

    test "unset or blank is RS256, and either exact name is kept" do
      for value <- [nil, "", "  ", "RS256"], do: assert(id_token_alg(value) == "RS256")
      assert id_token_alg("ML-DSA-65") == "ML-DSA-65"
    end

    test "anything else stops the boot, naming the variable" do
      for value <- ["ML-DSA-66", "ml-dsa-65", " ML-DSA-65", "HS256", "none"] do
        assert_raise ArgumentError, ~r/OIDC_ID_TOKEN_ALG=.*RS256.*ML-DSA-65/, fn ->
          id_token_alg(value)
        end
      end
    end

    test "is not read when SSO isn't compiled in" do
      previous = Application.fetch_env!(:kiln_cms, :sso_oidc)
      on_exit(fn -> Application.put_env(:kiln_cms, :sso_oidc, previous) end)
      Application.put_env(:kiln_cms, :sso_oidc, enabled: false)

      assert id_token_alg("nonsense") == nil
    end
  end

  describe "DATABASE_SSL (#606)" do
    test "unset encrypts — the safe default is unchanged" do
      assert encrypts?(nil)
    end

    test "every on-spelling encrypts, whatever the case or padding" do
      # The regression: `True`, `TRUE` and `" true "` all fell through to
      # `false` and silently downgraded the connection to plaintext.
      for value <- ["true", "True", "TRUE", " true ", "1", "yes", "on", "On"] do
        assert encrypts?(value),
               "DATABASE_SSL=#{inspect(value)} must not disable Postgres TLS"
      end
    end

    test "an explicit off-spelling still disables it, for providers without TLS" do
      for value <- ["false", "False", "0", "no", "off", "OFF"] do
        assert repo_ssl(value) == false
      end
    end

    test "an unrecognized value keeps TLS on and warns, rather than downgrading" do
      for value <- ["enabled", ~s("true"), "y", "maybe"] do
        assert encrypts?(value),
               "DATABASE_SSL=#{inspect(value)} must not be read as a request for plaintext"
      end
    end

    test "TLS options ride on `:ssl` when TLS is on, and `:ssl` is false when off" do
      # Postgrex takes its TLS options on `:ssl` and merges them over its secure
      # defaults; the deprecated `:ssl_opts` key is used verbatim and logs a
      # warning on every connect, so it must not come back.
      on = eval(%{"DATABASE_SSL" => "True"}) |> get_in([:kiln_cms, KilnCMS.Repo])
      assert on[:ssl] == [verify: :verify_none]
      refute Keyword.has_key?(on, :ssl_opts)

      off = eval(%{"DATABASE_SSL" => "false"}) |> get_in([:kiln_cms, KilnCMS.Repo])
      assert off[:ssl] == false
      refute Keyword.has_key?(off, :ssl_opts)
    end

    # #3821: the Postgres and SMTP relay TLS options come from
    # `KilnCMS.Crypto.TLS`, like every other call site's
    # (`KilnCMS.Crypto.TLSTest`).
    test "the Postgres and SMTP relay TLS options go through KilnCMS.Crypto.TLS" do
      alias KilnCMS.Test.CryptoTLSTrace, as: Trace

      {config, calls} =
        Trace.calls(fn ->
          eval(%{"MAIL_MODE" => "smtp", "SMTP_HOST" => "smtp.example.com"})
        end)

      assert Trace.links(calls, :client_opts) == [:database, :mail]
      assert get_in(config, [:kiln_cms, KilnCMS.Repo, :ssl]) == [verify: :verify_none]

      {_config, calls} = Trace.calls(fn -> eval(%{"DATABASE_SSL" => "false"}) end)
      assert Trace.links(calls, :client_opts) == []
    end
  end

  describe "KILN_CRYPTO_PROFILE (#3822)" do
    @strict_tls [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]
    @smtp %{"MAIL_MODE" => "smtp", "SMTP_HOST" => "smtp.example.com"}

    defp crypto_profile(config), do: get_in(config, [:kiln_cms, KilnCMS.Crypto.TLS, :profile])
    defp crypto_repo_ssl(config), do: get_in(config, [:kiln_cms, KilnCMS.Repo, :ssl])
    defp crypto_smtp_tls(config), do: get_in(config, [:kiln_cms, KilnCMS.Mailer, :tls_options])

    test "unset: pq_preferred, and Postgres and the relay get only their own options" do
      config = eval(@smtp)
      assert crypto_profile(config) == :pq_preferred
      assert crypto_repo_ssl(config) == [verify: :verify_none]
      refute Keyword.has_key?(crypto_smtp_tls(config), :supported_groups)
    end

    test "pq_required: Postgres and the SMTP relay offer only the hybrid over TLS 1.3" do
      config = eval(Map.put(@smtp, "KILN_CRYPTO_PROFILE", "pq_required"))
      assert crypto_profile(config) == :pq_required
      assert crypto_repo_ssl(config) == [verify: :verify_none] ++ @strict_tls
      assert Keyword.take(crypto_smtp_tls(config), [:versions, :supported_groups]) == @strict_tls
    end

    test "any other value stops the node from booting" do
      assert_raise ArgumentError, ~r/KILN_CRYPTO_PROFILE="strict" is not a profile/, fn ->
        eval(%{"KILN_CRYPTO_PROFILE" => "strict"})
      end
    end
  end

  describe "TLS options an overlay sets in config/project.exs" do
    # A release starts from the compile-time config and merges what runtime.exs
    # returns over it, with `Config.Reader.merge/2` (`Config.Provider`).
    defp over_project(project, vars),
      do: Config.Reader.merge([kiln_cms: project], eval(vars))[:kiln_cms]

    # The fix `mix kiln.crypto.check` gives for a Postgres that leaves out TLS
    # 1.3's middlebox message (#4075).
    test "KilnCMS.Repo's middlebox_comp_mode survives the runtime ssl options" do
      project = [{KilnCMS.Repo, [ssl: [middlebox_comp_mode: false]]}]

      ssl = over_project(project, %{})[KilnCMS.Repo][:ssl]
      assert Enum.sort(ssl) == [middlebox_comp_mode: false, verify: :verify_none]

      strict =
        over_project(project, %{"KILN_CRYPTO_PROFILE" => "pq_required"})[KilnCMS.Repo][:ssl]

      assert strict[:middlebox_comp_mode] == false
      assert Keyword.take(strict, [:versions, :supported_groups]) == @strict_tls

      assert over_project(project, %{"DATABASE_SSL" => "false"})[KilnCMS.Repo][:ssl] == false
    end

    # #4074: the override that breaks every send, as a release would load it.
    test "a mailer limited to TLS 1.2 there is warned about at boot" do
      project = [{KilnCMS.Mailer, [tls_options: [versions: [:"tlsv1.2"]]]}]
      warning = &KilnCMS.Config.MailerTLS.boot_warning(&1[KilnCMS.Mailer])

      assert project |> over_project(@smtp) |> warning.() =~ "middlebox_comp_mode"
      assert [] |> over_project(@smtp) |> warning.() == nil

      # Sends without TLS, so without those options.
      off = Map.put(@smtp, "SMTP_TLS", "false")
      assert project |> over_project(off) |> warning.() == nil

      # The profile's own versions win over the overlay's.
      strict = Map.put(@smtp, "KILN_CRYPTO_PROFILE", "pq_required")
      assert project |> over_project(strict) |> warning.() == nil
    end
  end

  describe "KILN_PUSH_PAYLOAD (#3825)" do
    defp push_payload(vars), do: vars |> eval() |> get_in([:kiln_cms, KilnCMS.Push, :payload])

    test "unset or blank leaves it to the crypto profile" do
      assert push_payload(%{}) == nil
      assert push_payload(%{"KILN_PUSH_PAYLOAD" => " "}) == nil
    end

    test "full and minimal, in any case" do
      assert push_payload(%{"KILN_PUSH_PAYLOAD" => "minimal"}) == :minimal
      assert push_payload(%{"KILN_PUSH_PAYLOAD" => " Full "}) == :full
    end

    test "any other value stops the node from booting" do
      assert_raise ArgumentError, ~r/KILN_PUSH_PAYLOAD="minimum" is not a payload/, fn ->
        eval(%{"KILN_PUSH_PAYLOAD" => "minimum"})
      end
    end
  end

  describe "KILN_WORKFLOW_MAIL_CONTENTS" do
    defp mail_contents(vars),
      do: vars |> eval() |> get_in([:kiln_cms, KilnCMS.Notifications.MailContents, :mode])

    test "unset or blank leaves it to the crypto profile" do
      assert mail_contents(%{}) == nil
      assert mail_contents(%{"KILN_WORKFLOW_MAIL_CONTENTS" => " "}) == nil
    end

    test "full and minimal, in any case" do
      assert mail_contents(%{"KILN_WORKFLOW_MAIL_CONTENTS" => "minimal"}) == :minimal
      assert mail_contents(%{"KILN_WORKFLOW_MAIL_CONTENTS" => " Full "}) == :full
    end

    test "any other value stops the node from booting" do
      assert_raise ArgumentError, ~r/KILN_WORKFLOW_MAIL_CONTENTS="none" is not a setting/, fn ->
        eval(%{"KILN_WORKFLOW_MAIL_CONTENTS" => "none"})
      end
    end
  end

  describe "DATABASE_SSL_CACERTFILE" do
    defp ssl_opts(vars), do: vars |> eval() |> get_in([:kiln_cms, KilnCMS.Repo, :ssl])

    test "a path switches on peer verification" do
      opts = ssl_opts(%{"DATABASE_SSL_CACERTFILE" => "/etc/ssl/ca.pem"})

      assert opts[:verify] == :verify_peer
      assert opts[:cacertfile] == "/etc/ssl/ca.pem"
    end

    test "unset falls back to encrypted-but-unverified" do
      assert ssl_opts(%{}) == [verify: :verify_none]
    end

    test "a blank value falls back too, rather than verifying against an empty path" do
      # `DATABASE_SSL_CACERTFILE=` is a routine .env/compose artifact. Matching
      # only `nil` sent it to verify_peer with `cacertfile: ""`, so :ssl failed
      # to read the bundle and every connection died at boot — the opposite of
      # the fallback this branch exists to provide.
      for blank <- ["", " ", "\t"] do
        assert ssl_opts(%{"DATABASE_SSL_CACERTFILE" => blank}) == [verify: :verify_none],
               "DATABASE_SSL_CACERTFILE=#{inspect(blank)} must read as unset"
      end
    end
  end

  describe "PHX_SERVER" do
    defp serves?(value) do
      %{"PHX_SERVER" => value} |> eval() |> get_in([:kiln_cms, KilnCMSWeb.Endpoint, :server])
    end

    test "an explicit off-spelling does not start the server" do
      # The regression: every string is truthy in Elixir, so the generator's
      # bare `if System.get_env("PHX_SERVER")` started the server on `false`.
      # Nothing catches it either way — the release boots, migrates, and answers
      # `bin/kiln_cms rpc`, which is all the Docker healthcheck checks.
      for value <- ["false", "False", "FALSE", "0", "no", "off", " OFF "] do
        refute serves?(value), "PHX_SERVER=#{inspect(value)} must not start the server"
      end
    end

    test "any other value starts it, including blank and unrecognized" do
      # Documented as "any truthy value", and blank is truthy: reading
      # `PHX_SERVER=` as "do not serve HTTP" would be a silent outage on
      # upgrade for anyone whose manifest declares the variable empty.
      for value <- ["true", "1", "yes", "on", "please", "", " "] do
        assert serves?(value) == true, "PHX_SERVER=#{inspect(value)} must start the server"
      end
    end

    test "unset does not start it" do
      refute serves?(nil)
    end
  end

  describe "ECTO_IPV6" do
    defp socket_options(value) do
      %{"ECTO_IPV6" => value}
      |> eval()
      |> get_in([:kiln_cms, KilnCMS.Repo, :socket_options])
    end

    test "unset stays on IPv4" do
      assert socket_options(nil) == []
    end

    test "on-spellings select inet6 regardless of case" do
      for value <- ["true", "TRUE", " 1 ", "yes", "on"] do
        assert socket_options(value) == [:inet6],
               "ECTO_IPV6=#{inspect(value)} should select inet6"
      end
    end

    test "off-spellings and unrecognized values stay on IPv4" do
      for value <- ["false", "Off", "0", "gibberish"] do
        assert socket_options(value) == []
      end
    end
  end

  describe "VISUAL_EDITING_ENABLED" do
    defp visual_editing(value) do
      %{"VISUAL_EDITING_ENABLED" => value}
      |> eval()
      |> get_in([:kiln_cms, :visual_editing_enabled])
    end

    test "unset writes nothing, leaving the compiled default in force" do
      assert visual_editing(nil) == nil
    end

    test "off-spellings disable the bridge in any case" do
      # `False` used to leave the bridge ON, contradicting
      # docs/environment-variables.md, which documents `false`/`0`/`no`/`off`.
      for value <- ["false", "False", "FALSE", " off ", "0", "no", "OFF"] do
        assert visual_editing(value) == false,
               "VISUAL_EDITING_ENABLED=#{inspect(value)} should disable the bridge"
      end
    end

    test "on-spellings enable it explicitly" do
      for value <- ["true", "True", "1", "yes", "On"] do
        assert visual_editing(value) == true
      end
    end

    test "an unrecognized value writes nothing rather than reading as on" do
      assert visual_editing("enabled") == nil
    end
  end

  describe "KILN_API_REJECT_INVALID_BEARER (#2161, ADR 0012)" do
    defp reject_invalid_bearer(value) do
      %{"KILN_API_REJECT_INVALID_BEARER" => value}
      |> eval()
      |> get_in([:kiln_cms, KilnCMSWeb.Plugs.ApiKeyAuth, :reject_invalid_bearer])
    end

    test "unset writes nothing, so the plug's default (on) applies" do
      assert reject_invalid_bearer(nil) == nil
      assert reject_invalid_bearer("enabled") == nil
    end

    test "an off-spelling turns it off (the escape hatch)" do
      for value <- ["false", "False", "0", "no", "off"] do
        assert reject_invalid_bearer(value) == false
      end
    end

    test "an on-spelling writes on" do
      assert reject_invalid_bearer("true") == true
    end
  end

  describe "TRUSTED_PROXIES and TRUSTED_PROXY_HEADER (ADR 0123)" do
    defp proxies(vars),
      do: vars |> eval() |> Keyword.fetch!(:kiln_cms) |> Keyword.take(proxy_keys())

    defp proxy_keys, do: [:trusted_proxies, :trusted_proxy_header]

    test "unset: no proxy, and X-Forwarded-For once there is one" do
      assert Enum.sort(proxies(%{})) ==
               [trusted_proxies: [], trusted_proxy_header: {:header, "x-forwarded-for"}]
    end

    test "the list is trimmed and the header name is taken in any case" do
      config =
        proxies(%{
          "TRUSTED_PROXIES" => "10.0.0.0/8, 172.16.0.0/12,\n",
          "TRUSTED_PROXY_HEADER" => " X-Real-IP "
        })

      assert config[:trusted_proxies] == ["10.0.0.0/8", "172.16.0.0/12"]
      assert config[:trusted_proxy_header] == {:header, "x-real-ip"}
    end

    test "blank is unset; a value with no entry in it is a list that does not parse" do
      for blank <- ["", " ", "\n"],
          do: assert(proxies(%{"TRUSTED_PROXIES" => blank})[:trusted_proxies] == [])

      for value <- [",", " , ,\n"] do
        assert [entry] = proxies(%{"TRUSTED_PROXIES" => value})[:trusted_proxies]
        assert {:error, _reason} = KilnCMS.Security.Cidr.parse(entry)
      end
    end

    test "none, in any case and trimmed, is stored as the one entry none" do
      for value <- ["none", "NONE", "None", " none ", "none\n"] do
        assert proxies(%{"TRUSTED_PROXIES" => value})[:trusted_proxies] == ["none"],
               inspect(value)
      end
    end

    test "none beside anything else is a list that does not parse, never none" do
      for value <- [
            "none,10.0.0.0/8",
            "10.0.0.0/8, NONE",
            "none,",
            ",none",
            "none,none",
            "none x"
          ] do
        entries = proxies(%{"TRUSTED_PROXIES" => value})[:trusted_proxies]

        assert entries not in [[], ["none"]], inspect(value)

        assert Enum.any?(entries, &(KilnCMS.Security.Cidr.parse(&1) == {:error, :invalid})),
               inspect(value)
      end
    end

    test "an unknown header boots, and is refused rather than read as the default" do
      assert {:refused, "true-client-ip", reason} =
               proxies(%{"TRUSTED_PROXY_HEADER" => "True-Client-IP"})[:trusted_proxy_header]

      assert reason =~ "TRUSTED_PROXY_HEADER"
    end
  end

  describe "GRAPHQL_INTROSPECTION_ENABLED" do
    defp introspection(value) do
      %{"GRAPHQL_INTROSPECTION_ENABLED" => value}
      |> eval()
      |> get_in([:kiln_cms, :graphql_introspection])
    end

    # `config/prod.exs` sets `false`, but that file is not what `eval/1` runs,
    # so "writes nothing" is the observable form of "the build's setting stands".
    test "unset writes nothing, leaving the production build's `false` in force" do
      assert introspection(nil) == nil
    end

    test "on-spellings turn introspection back on" do
      for value <- ["true", "True", " 1 ", "yes", "On"] do
        assert introspection(value) == true
      end
    end

    test "off-spellings write an explicit false" do
      for value <- ["false", "0", "no", "OFF"] do
        assert introspection(value) == false
      end
    end

    test "an unrecognized value writes nothing rather than reading as on" do
      assert introspection("enabled") == nil
    end
  end

  # #2222: SFTP's private hosts are a list of their own, so allowing a host
  # for S3 opens none of its SSH ports, and the other way round.
  describe "BACKUP_SFTP_PRIVATE_HOSTS" do
    test "unset writes nothing" do
      assert get_in(eval(%{}), [:kiln_cms, KilnCMS.Backups.Destination.Sftp]) == nil
    end

    test "a list of exact names, apart from S3's" do
      config =
        eval(%{
          "BACKUP_SFTP_PRIVATE_HOSTS" => " NAS.lan, 10.0.0.5, sftp://x.lan ",
          "BACKUP_S3_PRIVATE_HOSTS" => "minio.lan"
        })

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Destination.Sftp, :private_hosts]) ==
               ["nas.lan", "10.0.0.5"]

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Destination.S3, :private_hosts]) ==
               ["minio.lan"]
    end
  end

  describe "BACKUP_WEBDAV_PRIVATE_HOSTS" do
    test "unset writes nothing" do
      assert get_in(eval(%{}), [:kiln_cms, KilnCMS.Backups.Destination.Webdav]) == nil
    end

    test "a list of exact names, apart from S3's and SFTP's" do
      config =
        eval(%{
          "BACKUP_WEBDAV_PRIVATE_HOSTS" => " NAS.lan, 10.0.0.5, https://x.lan ",
          "BACKUP_S3_PRIVATE_HOSTS" => "minio.lan",
          "BACKUP_SFTP_PRIVATE_HOSTS" => "sftp.lan"
        })

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Destination.Webdav, :private_hosts]) ==
               ["nas.lan", "10.0.0.5"]

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Destination.S3, :private_hosts]) ==
               ["minio.lan"]

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Destination.Sftp, :private_hosts]) ==
               ["sftp.lan"]
    end
  end

  describe "KILN_UPDATE_CHECK" do
    defp update_check(value) do
      %{"KILN_UPDATE_CHECK" => value}
      |> eval()
      |> get_in([:kiln_cms, Kiln.Updates])
    end

    test "unset writes nothing, so the compiled default (enabled) stands" do
      updates = update_check(nil)
      assert updates == nil or not Keyword.has_key?(updates, :enabled)
    end

    test "off-spellings disable the outbound check in any case" do
      for value <- ["false", "FALSE", "Off", "0", "no"] do
        assert update_check(value)[:enabled] == false,
               "KILN_UPDATE_CHECK=#{inspect(value)} should stop the outbound request"
      end
    end

    test "on-spellings enable it explicitly, overriding an overlay that turned it off" do
      assert update_check("True")[:enabled] == true
    end

    test "an unrecognized value leaves the setting alone" do
      updates = update_check("nope")
      assert updates == nil or not Keyword.has_key?(updates, :enabled)
    end
  end

  # #1877. Blank must read as unset (the default feed, gated on upstream), and
  # only an off-spelling — not an empty compose value — turns the leg off.
  describe "KILN_UPDATE_FEED_URL" do
    defp feed_url(value) do
      %{"KILN_UPDATE_FEED_URL" => value}
      |> eval()
      |> get_in([:kiln_cms, Kiln.Updates])
      |> Kernel.||([])
      |> Keyword.fetch(:feed_url)
    end

    test "unset or blank writes nothing, so the default applies" do
      assert feed_url(nil) == :error
      assert feed_url("  ") == :error
    end

    test "an off-spelling writes false, turning the feed leg off" do
      for value <- ["false", "OFF", "0", "no"] do
        assert feed_url(value) == {:ok, false}
      end
    end

    test "a URL is written trimmed" do
      assert feed_url(" https://site.example/api/json/entries/published\n") ==
               {:ok, "https://site.example/api/json/entries/published"}
    end
  end

  # #2244. Unset must write nothing, so the check keeps following
  # KILN_UPDATE_CHECK; only an explicit value overrides it.
  describe "KILN_PLUGIN_HEALTH_CHECK" do
    defp plugin_health(vars) do
      vars
      |> eval()
      |> get_in([:kiln_cms, Kiln.Plugins.Health])
      |> Kernel.||([])
    end

    test "unset writes nothing, so the check follows KILN_UPDATE_CHECK" do
      refute Keyword.has_key?(plugin_health(%{"KILN_PLUGIN_HEALTH_CHECK" => nil}), :enabled)

      config = eval(%{"KILN_UPDATE_CHECK" => "false"})
      assert get_in(config, [:kiln_cms, Kiln.Updates, :enabled]) == false
      refute Keyword.has_key?(get_in(config, [:kiln_cms, Kiln.Plugins.Health]) || [], :enabled)
    end

    test "off-spellings disable it, on-spellings enable it explicitly" do
      for value <- ["false", "OFF", "0", "no"] do
        assert plugin_health(%{"KILN_PLUGIN_HEALTH_CHECK" => value})[:enabled] == false
      end

      assert plugin_health(%{"KILN_PLUGIN_HEALTH_CHECK" => "True"})[:enabled] == true
    end

    test "an explicit on overrides KILN_UPDATE_CHECK=false" do
      config = plugin_health(%{"KILN_UPDATE_CHECK" => "false", "KILN_PLUGIN_HEALTH_CHECK" => "1"})
      assert config[:enabled] == true
    end

    test "an unrecognized value leaves the setting alone" do
      refute Keyword.has_key?(plugin_health(%{"KILN_PLUGIN_HEALTH_CHECK" => "nope"}), :enabled)
    end
  end

  describe "KILN_SECURITY_NOTICES_URL" do
    defp notices_url(value) do
      %{"KILN_SECURITY_NOTICES_URL" => value}
      |> eval()
      |> get_in([:kiln_cms, Kiln.SecurityNotices])
      |> Kernel.||([])
      |> Keyword.fetch(:url)
    end

    test "unset or blank writes nothing, so the default applies" do
      assert notices_url(nil) == :error
      assert notices_url("  ") == :error
    end

    test "an off-spelling writes false" do
      for value <- ["false", "OFF", "0", "no"] do
        assert notices_url(value) == {:ok, false}
      end
    end

    test "a URL is written trimmed" do
      assert notices_url(" https://site.example/api/json/entries/published\n") ==
               {:ok, "https://site.example/api/json/entries/published"}
    end
  end

  describe "KILN_PLUGIN_STALE_MONTHS" do
    defp stale_months(value) do
      %{"KILN_PLUGIN_STALE_MONTHS" => value}
      |> eval()
      |> get_in([:kiln_cms, Kiln.Plugins.Health])
      |> Kernel.||([])
      |> Keyword.get(:stale_after_months)
    end

    test "a positive integer is written; anything else writes nothing" do
      assert stale_months("12") == 12
      assert stale_months(nil) == nil
      assert stale_months("0") == nil
      assert stale_months("soon") == nil
    end
  end

  describe "KILN_ANONYMOUS_MAIL_* / KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY" do
    @ceiling KilnCMS.Mail.AnonymousCeiling
    @confirmation KilnCMS.Newsletter.ConfirmationThrottle

    defp anonymous_mail(vars, env \\ :prod) do
      {config, stderr} = eval_io(vars, env)

      written = %{
        site: get_in(config, [:kiln_cms, @ceiling, :site_hourly]),
        instance: get_in(config, [:kiln_cms, @ceiling, :instance_hourly]),
        address: get_in(config, [:kiln_cms, @confirmation, :instance_daily])
      }

      {written, stderr}
    end

    test "unset writes nothing, so the built-in defaults stand" do
      assert {%{site: nil, instance: nil, address: nil}, _stderr} = anonymous_mail(%{})
    end

    test "an in-range integer is written, trimmed" do
      assert {%{site: 50, instance: 9000, address: 2}, _stderr} =
               anonymous_mail(%{
                 "KILN_ANONYMOUS_MAIL_SITE_HOURLY" => " 50 ",
                 "KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY" => "9000",
                 "KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY" => "2"
               })
    end

    test "the bounds of each range are accepted" do
      assert {%{site: 1, instance: 1, address: 1}, _} =
               anonymous_mail(%{
                 "KILN_ANONYMOUS_MAIL_SITE_HOURLY" => "1",
                 "KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY" => "1",
                 "KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY" => "1"
               })

      assert {%{site: 1_000_000, instance: 10_000_000, address: 1_000}, _} =
               anonymous_mail(%{
                 "KILN_ANONYMOUS_MAIL_SITE_HOURLY" => "1000000",
                 "KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY" => "10000000",
                 "KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY" => "1000"
               })
    end

    test "zero, out of range or not an integer keeps the default and warns" do
      cases = [
        {"KILN_ANONYMOUS_MAIL_SITE_HOURLY", :site, ["0", "1000001", "-5", "lots", "2.5"]},
        {"KILN_ANONYMOUS_MAIL_INSTANCE_HOURLY", :instance, ["0", "10000001", "many"]},
        {"KILN_NEWSLETTER_CONFIRM_ADDRESS_DAILY", :address, ["0", "1001", "five"]}
      ]

      for {var, key, values} <- cases, value <- values do
        {written, stderr} = anonymous_mail(%{var => value})

        assert Map.fetch!(written, key) == nil,
               "#{var}=#{inspect(value)} must not be interpreted"

        assert stderr =~ "#{var} is set to", "#{var}=#{inspect(value)} should warn"
      end
    end

    test "the suite's own environment never reads them" do
      assert {%{site: nil, instance: nil, address: nil}, _stderr} =
               anonymous_mail(%{"KILN_ANONYMOUS_MAIL_SITE_HOURLY" => "7"}, :test)
    end
  end

  describe "KILN_SIGN_IN_INSTANCE_CHALLENGE" do
    defp instance_challenge(vars, env \\ :prod) do
      {config, stderr} = eval_io(vars, env)
      {get_in(config, [:kiln_cms, KilnCMS.Accounts.SignInVelocity, :instance_challenge]), stderr}
    end

    test "unset writes nothing, so the built-in default (on) stands" do
      assert {nil, _stderr} = instance_challenge(%{})
      assert {nil, _stderr} = instance_challenge(%{"KILN_SIGN_IN_INSTANCE_CHALLENGE" => ""})
    end

    test "off-spellings turn it off in any case" do
      for value <- ["false", "0", "no", " OFF "] do
        assert {false, _stderr} =
                 instance_challenge(%{"KILN_SIGN_IN_INSTANCE_CHALLENGE" => value})
      end
    end

    test "on-spellings write on" do
      for value <- ["true", "1", "Yes"] do
        assert {true, _stderr} = instance_challenge(%{"KILN_SIGN_IN_INSTANCE_CHALLENGE" => value})
      end
    end

    test "an unrecognized value writes nothing and warns, rather than reading as off" do
      assert {nil, stderr} =
               instance_challenge(%{"KILN_SIGN_IN_INSTANCE_CHALLENGE" => "disabled"})

      assert stderr =~ "KILN_SIGN_IN_INSTANCE_CHALLENGE is set to"
    end

    test "the suite's own environment never reads it" do
      assert {nil, _stderr} =
               instance_challenge(%{"KILN_SIGN_IN_INSTANCE_CHALLENGE" => "false"}, :test)
    end
  end

  describe "CHALLENGE_API_SIGN_IN" do
    defp api_sign_in(vars) do
      config = eval(vars)

      {get_in(config, [:kiln_cms, KilnCMS.Challenge])
       |> List.wrap()
       |> Keyword.fetch(:api_sign_in), get_in(config, [:kiln_cms, :config_warnings])}
    end

    test "unset writes nothing, so a deployment that never chose can be told apart" do
      assert {:error, []} = api_sign_in(%{})
      assert {:error, []} = api_sign_in(%{"CHALLENGE_API_SIGN_IN" => ""})
    end

    test "true and false are written as set" do
      assert {{:ok, true}, []} = api_sign_in(%{"CHALLENGE_API_SIGN_IN" => "true"})
      assert {{:ok, false}, []} = api_sign_in(%{"CHALLENGE_API_SIGN_IN" => " False "})
    end

    test "an unrecognized value writes nothing and is recorded for the posture check" do
      assert {:error, [{"CHALLENGE_API_SIGN_IN", "sometimes", :boolean}]} =
               api_sign_in(%{"CHALLENGE_API_SIGN_IN" => "sometimes"})
    end
  end

  describe "KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS / KILN_BILLING_WEBHOOK_PURGE_CRON (#3303)" do
    defp retention_io(value) do
      {config, stderr} = eval_io(%{"KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS" => value}, :prod)
      {get_in(config, [:kiln_cms, :billing_webhook_event_retention_days]), stderr}
    end

    test "days from 7 up are written" do
      assert {7, ""} = retention_io("7")
      assert {90, ""} = retention_io(" 90 ")
    end

    test "unset writes nothing, so the 30-day default stands" do
      assert {nil, ""} = retention_io(nil)
    end

    # Below 7 the dedupe record would not outlive the provider's 3-day retry
    # window, and a redelivered event would be processed twice.
    test "below 7, or not a number, warns and writes nothing" do
      for value <- ["6", "0", "-1", "thirty", "36501"] do
        {written, stderr} = retention_io(value)
        assert written == nil, "#{inspect(value)} was written"

        assert stderr =~ "KILN_BILLING_WEBHOOK_EVENT_RETENTION_DAYS",
               "#{inspect(value)} was silent"
      end
    end

    test "the purge schedule is overridable, and `false` turns it off" do
      purge_cron = fn value ->
        %{"KILN_BILLING_WEBHOOK_PURGE_CRON" => value}
        |> eval()
        |> get_in([:kiln_cms, :billing_webhook_purge_cron])
      end

      assert purge_cron.("15 2 * * *") == "15 2 * * *"
      assert purge_cron.("false") == "false"
      assert purge_cron.(nil) == nil
    end
  end

  describe "KILN_DOCUMENT_EVENT_RETENTION_DAYS / KILN_DOCUMENT_EVENT_PRUNE_CRON" do
    defp document_event_retention_io(value) do
      {config, stderr} = eval_io(%{"KILN_DOCUMENT_EVENT_RETENTION_DAYS" => value}, :prod)
      {get_in(config, [:kiln_cms, :document_event_retention_days]), stderr}
    end

    test "days are written, and 0 keeps everything" do
      assert {0, ""} = document_event_retention_io("0")
      assert {30, ""} = document_event_retention_io(" 30 ")
    end

    test "unset writes nothing, so the 90-day default stands" do
      assert {nil, ""} = document_event_retention_io(nil)
    end

    test "negative, too large, or not a number warns and writes nothing" do
      for value <- ["-1", "ninety", "36501"] do
        {written, stderr} = document_event_retention_io(value)
        assert written == nil, "#{inspect(value)} was written"

        assert stderr =~ "KILN_DOCUMENT_EVENT_RETENTION_DAYS",
               "#{inspect(value)} was silent"
      end
    end

    test "the prune schedule is overridable, and `false` turns it off" do
      prune_cron = fn value ->
        %{"KILN_DOCUMENT_EVENT_PRUNE_CRON" => value}
        |> eval()
        |> get_in([:kiln_cms, :document_event_prune_cron])
      end

      assert prune_cron.("15 2 * * *") == "15 2 * * *"
      assert prune_cron.("false") == "false"
      assert prune_cron.(nil) == nil
    end
  end

  describe "KILN_ANALYTICS_REFERRERS (#619)" do
    defp analytics_referrers(value) do
      %{"KILN_ANALYTICS_REFERRERS" => value}
      |> eval()
      |> get_in([:kiln_cms, :analytics_referrers])
    end

    test "unset writes nothing, so the compiled default (disabled) stands" do
      referrers = analytics_referrers(nil)
      assert referrers == nil or not Keyword.has_key?(referrers, :enabled)
    end

    test "on-spellings enable it in any case" do
      for value <- ["true", "True", "1", "yes", "On"] do
        assert analytics_referrers(value)[:enabled] == true,
               "KILN_ANALYTICS_REFERRERS=#{inspect(value)} should enable referrer attribution"
      end
    end

    test "off-spellings leave it disabled, explicitly" do
      for value <- ["false", "FALSE", "Off", "0", "no"] do
        assert analytics_referrers(value)[:enabled] == false
      end
    end

    test "an unrecognized value leaves the setting alone" do
      referrers = analytics_referrers("enabled")
      assert referrers == nil or not Keyword.has_key?(referrers, :enabled)
    end
  end

  describe "KILN_ANALYTICS_LOW_COUNT_THRESHOLD (#620)" do
    # Not a boolean, but it does go through KilnCMS.Config.Env since #1009 —
    # `Env.positive_integer/1`, the same shared reader as KILN_READING_TIME_WPM
    # and the two `BACKUP_*` counts, which each used to hand-roll the parse.
    defp low_count_threshold(value) do
      {config, stderr} = eval_io(%{"KILN_ANALYTICS_LOW_COUNT_THRESHOLD" => value}, :prod)
      {get_in(config, [:kiln_cms, :analytics_referrers, :low_count_threshold]), stderr}
    end

    test "unset writes nothing, so the compiled default (5) stands" do
      assert {nil, _stderr} = low_count_threshold(nil)
    end

    test "a positive integer is written" do
      assert {12, _stderr} = low_count_threshold("12")
    end

    test "surrounding whitespace is trimmed" do
      assert {7, _stderr} = low_count_threshold("  7  ")
    end

    test "zero, a negative number, or a non-integer value keeps the default and warns" do
      for value <- ["0", "-1", "five", "3.5", "7 days"] do
        {threshold, stderr} = low_count_threshold(value)

        assert threshold == nil,
               "KILN_ANALYTICS_LOW_COUNT_THRESHOLD=#{inspect(value)} must not be interpreted"

        assert stderr =~ "KILN_ANALYTICS_LOW_COUNT_THRESHOLD is set to",
               "#{inspect(value)} should warn rather than be silently swallowed"

        assert stderr =~ "not a positive integer"
      end
    end

    test "blank reads as unset and warns about nothing (#1009)" do
      # This changed with the shared reader: the hand-rolled parse here treated
      # `VAR=` as a bad value and warned. `Env.fetch/1` has always read blank as
      # unset, and `VAR=` in a compose file is how an operator writes "leave
      # this alone" — warning about it is noise on every boot. Either way the
      # default stands, so only the warning differs.
      for value <- ["", " ", "\t"] do
        assert {nil, stderr} = low_count_threshold(value)
        refute stderr =~ "KILN_ANALYTICS_LOW_COUNT_THRESHOLD"
      end
    end

    test "it deep-merges with KILN_ANALYTICS_REFERRERS rather than clobbering it" do
      config =
        eval(%{"KILN_ANALYTICS_REFERRERS" => "true", "KILN_ANALYTICS_LOW_COUNT_THRESHOLD" => "3"})

      referrers = get_in(config, [:kiln_cms, :analytics_referrers])
      assert referrers[:enabled] == true
      assert referrers[:low_count_threshold] == 3
    end
  end

  describe "ASK_RERANK (the search-ranking report, P7)" do
    # The ask-only reranking switch. Read with `fetch/1` so that an unset
    # variable writes nothing — a project overlay's `config :kiln_cms,
    # KilnCMS.Ask, rerank: true` must survive a deploy that never mentions
    # the variable, and an explicit `false` must be able to switch it off.
    defp ask_rerank(value, env \\ :prod) do
      {config, stderr} = eval_io(%{"ASK_RERANK" => value}, env)

      written =
        case get_in(config, [:kiln_cms, KilnCMS.Ask, :rerank]) do
          nil -> :not_written
          bool -> bool
        end

      {written, stderr}
    end

    test "on-spellings enable it, in any case and with surrounding space" do
      for value <- ["true", "TRUE", " true ", "1", "yes", "on"] do
        assert {true, _} = ask_rerank(value), "expected #{inspect(value)} to enable it"
      end
    end

    test "off-spellings write an explicit false, so an overlay's true can be overridden" do
      for value <- ["false", "False", " off ", "0", "no"] do
        assert {false, _} = ask_rerank(value), "expected #{inspect(value)} to disable it"
      end
    end

    test "unset writes nothing, leaving a project overlay's setting in force" do
      assert {:not_written, _} = ask_rerank(nil)
    end

    test "an unrecognized value writes nothing and warns, instead of reading as on" do
      for value <- ["enabled", "y", "maybe"] do
        {written, stderr} = ask_rerank(value)
        assert written == :not_written, "#{inspect(value)} must keep the default"
        assert stderr =~ "ASK_RERANK is set to an unrecognized value"
      end
    end

    test "the block is skipped under :test so the suite is deterministic" do
      assert {:not_written, _} = ask_rerank("true", :test)
    end
  end

  describe "SEARCH_RERANK_MODE / ASK_RERANK_MODE / ASK_RERANK_SCOPE / ASK_RERANK_PIN (#1937, #1938)" do
    # How a rerank combines with the fused order, and where the ask path
    # reranks. Each only overrides when set, like ASK_RERANK; an unusable
    # value keeps the configured one and is reported — never guessed at, and
    # never turned into an atom.
    defp written(vars, path, env \\ :prod) do
      {config, stderr} = eval_io(vars, env)

      written =
        case get_in(config, path) do
          nil -> :not_written
          value -> value
        end

      {written, stderr}
    end

    test "a rerank mode reads replace, rrf and rrf:<k>, for each scope" do
      for {var, path} <- [
            {"SEARCH_RERANK_MODE", [:kiln_cms, KilnCMS.Search, :rerank_mode]},
            {"ASK_RERANK_MODE", [:kiln_cms, KilnCMS.Ask, :rerank_mode]}
          ] do
        assert {:replace, _} = written(%{var => "replace"}, path)
        assert {{:rrf, 60}, _} = written(%{var => " RRF "}, path)
        assert {{:rrf, 30}, _} = written(%{var => "rrf:30"}, path)
        assert {:not_written, _} = written(%{var => nil}, path)
        assert {:not_written, _} = written(%{var => "  "}, path)

        {value, stderr} = written(%{var => "rrf:sixty"}, path)
        assert value == :not_written
        assert stderr =~ "#{var} is set to an unrecognized value"
        assert stderr =~ "rrf:<k>"
      end
    end

    test "ASK_RERANK_SCOPE is section or union" do
      path = [:kiln_cms, KilnCMS.Ask, :rerank_scope]
      assert {:union, _} = written(%{"ASK_RERANK_SCOPE" => "Union"}, path)
      assert {:section, _} = written(%{"ASK_RERANK_SCOPE" => "section"}, path)
      assert {:not_written, _} = written(%{"ASK_RERANK_SCOPE" => nil}, path)

      {value, stderr} = written(%{"ASK_RERANK_SCOPE" => "global"}, path)
      assert value == :not_written
      assert stderr =~ "ASK_RERANK_SCOPE is set to an unrecognized value"
    end

    test "ASK_RERANK_PIN is a flag that writes false as well as true" do
      path = [:kiln_cms, KilnCMS.Ask, :rerank_pin]
      assert {true, _} = written(%{"ASK_RERANK_PIN" => "true"}, path)
      assert {false, _} = written(%{"ASK_RERANK_PIN" => "off"}, path)
      assert {:not_written, _} = written(%{"ASK_RERANK_PIN" => nil}, path)
    end

    test "the block is skipped under :test" do
      vars = %{"SEARCH_RERANK_MODE" => "rrf", "ASK_RERANK_SCOPE" => "union"}
      assert {:not_written, _} = written(vars, [:kiln_cms, KilnCMS.Search, :rerank_mode], :test)
      assert {:not_written, _} = written(vars, [:kiln_cms, KilnCMS.Ask, :rerank_scope], :test)
    end
  end

  describe "SEARCH_CHUNK_LONG_DOCUMENTS (#1940)" do
    # Chunked document embeddings. `fetch/1`, as `ASK_RERANK` is: unset
    # writes nothing, so a project overlay's `chunk_long_documents: true`
    # survives a deploy that never mentions the variable.
    defp chunk_long_documents(value, env \\ :prod) do
      {config, stderr} = eval_io(%{"SEARCH_CHUNK_LONG_DOCUMENTS" => value}, env)

      written =
        case get_in(config, [:kiln_cms, KilnCMS.Search, :chunk_long_documents]) do
          nil -> :not_written
          bool -> bool
        end

      {written, stderr}
    end

    test "on- and off-spellings write the boolean" do
      for value <- ["true", " On ", "1"], do: assert({true, _} = chunk_long_documents(value))
      for value <- ["false", "OFF", "0"], do: assert({false, _} = chunk_long_documents(value))
    end

    test "unset writes nothing, leaving the compile-time default in force" do
      assert {:not_written, _} = chunk_long_documents(nil)
    end

    test "an unrecognized value keeps the default and warns" do
      {written, stderr} = chunk_long_documents("sometimes")
      assert written == :not_written
      assert stderr =~ "SEARCH_CHUNK_LONG_DOCUMENTS is set to an unrecognized value"
    end

    test "the block is prod-only" do
      assert {:not_written, _} = chunk_long_documents("true", :test)
    end
  end

  describe "SEARCH_* relevance-floor overrides (#1936)" do
    # The floor, the legs it judges and the IDF-coverage variant, each a
    # runtime override of compiled `KilnCMS.Search` config: unset writes
    # nothing, so a project overlay's value survives; an unusable value
    # writes nothing and warns, so a typo cannot loosen the floor.
    defp search_config(vars, env \\ :prod) do
      {config, stderr} = eval_io(vars, env)
      {get_in(config, [:kiln_cms, KilnCMS.Search]) || [], stderr}
    end

    test "unset writes none of them" do
      {search, _} = search_config(%{})
      refute Keyword.has_key?(search, :semantic_max_distance)
      refute Keyword.has_key?(search, :semantic_floor_legs)
      refute Keyword.has_key?(search, :keyword_any_idf_coverage)
    end

    test "SEARCH_SEMANTIC_MAX_DISTANCE sets the floor, 0.0 included" do
      for {value, parsed} <- [{"0.39", 0.39}, {" 0.35 ", 0.35}, {"0.0", 0.0}, {"0", 0.0}] do
        {search, _} = search_config(%{"SEARCH_SEMANTIC_MAX_DISTANCE" => value})
        assert search[:semantic_max_distance] == parsed, "#{inspect(value)}"
      end
    end

    test "an unusable SEARCH_SEMANTIC_MAX_DISTANCE writes nothing and warns" do
      for value <- ["3.9", "-1", "off", "0.39cos"] do
        {search, stderr} = search_config(%{"SEARCH_SEMANTIC_MAX_DISTANCE" => value})
        refute Keyword.has_key?(search, :semantic_max_distance), "#{inspect(value)}"
        assert stderr =~ "SEARCH_SEMANTIC_MAX_DISTANCE is set to an unrecognized value"
      end
    end

    test "SEARCH_SEMANTIC_FLOOR_LEGS becomes a list of leg atoms" do
      {search, _} =
        search_config(%{"SEARCH_SEMANTIC_FLOOR_LEGS" => "semantic,block,tag,keyword_any"})

      assert search[:semantic_floor_legs] == [:semantic, :block, :tag, :keyword_any]
    end

    test "a vouching leg, an unknown leg or a missing semantic leg writes nothing and warns" do
      for value <- [
            "semantic,block,tag,keyword",
            "semantic,block,tag,title",
            "semantic,block,tag,alias",
            "semantic,block,tag,bogus",
            "block,tag,keyword_any"
          ] do
        {search, stderr} = search_config(%{"SEARCH_SEMANTIC_FLOOR_LEGS" => value})
        refute Keyword.has_key?(search, :semantic_floor_legs), "#{inspect(value)}"
        assert stderr =~ "SEARCH_SEMANTIC_FLOOR_LEGS is set to an unrecognized value"
      end
    end

    test "SEARCH_KEYWORD_ANY_IDF_COVERAGE is a share in (0, 1]" do
      {search, _} = search_config(%{"SEARCH_KEYWORD_ANY_IDF_COVERAGE" => "0.6"})
      assert search[:keyword_any_idf_coverage] == 0.6

      for value <- ["0", "0.0", "1.5", "most"] do
        {search, stderr} = search_config(%{"SEARCH_KEYWORD_ANY_IDF_COVERAGE" => value})
        refute Keyword.has_key?(search, :keyword_any_idf_coverage), "#{inspect(value)}"
        assert stderr =~ "SEARCH_KEYWORD_ANY_IDF_COVERAGE is set to an unrecognized value"
      end
    end

    test "SEARCH_TERM_GATE turns the term-evidence gate off, and unset leaves it alone" do
      {search, _} = search_config(%{"SEARCH_TERM_GATE" => "false"})
      assert search[:term_gate_enabled] == false

      {search, _} = search_config(%{"SEARCH_TERM_GATE" => "true"})
      assert search[:term_gate_enabled] == true
      refute Keyword.has_key?(search, :term_gate)

      {search, _} = search_config(%{})
      refute Keyword.has_key?(search, :term_gate_enabled)

      {search, stderr} = search_config(%{"SEARCH_TERM_GATE" => "sometimes"})
      refute Keyword.has_key?(search, :term_gate_enabled)
      assert stderr =~ "SEARCH_TERM_GATE is set to an unrecognized value"
    end

    test "SEARCH_TERM_GATE_MIN_SHARE is a share in (0, 1], under its own key" do
      {search, _} = search_config(%{"SEARCH_TERM_GATE_MIN_SHARE" => "0.75"})
      assert search[:term_gate_min_share] == 0.75
      refute Keyword.has_key?(search, :term_gate_enabled)

      for value <- ["0", "1.5", "most"] do
        {search, stderr} = search_config(%{"SEARCH_TERM_GATE_MIN_SHARE" => value})
        refute Keyword.has_key?(search, :term_gate_min_share), "#{inspect(value)}"
        assert stderr =~ "SEARCH_TERM_GATE_MIN_SHARE is set to an unrecognized value"
      end
    end

    test "every one reaches :config_warnings, for the Logger and Sentry replay" do
      {config, _} =
        eval_io(
          %{
            "SEARCH_SEMANTIC_MAX_DISTANCE" => "off",
            "SEARCH_SEMANTIC_FLOOR_LEGS" => "keyword",
            "SEARCH_KEYWORD_ANY_IDF_COVERAGE" => "0"
          },
          :prod
        )

      vars = config |> get_in([:kiln_cms, :config_warnings]) |> Enum.map(&elem(&1, 0))

      assert "SEARCH_SEMANTIC_MAX_DISTANCE" in vars
      assert "SEARCH_SEMANTIC_FLOOR_LEGS" in vars
      assert "SEARCH_KEYWORD_ANY_IDF_COVERAGE" in vars
    end

    test "the block is skipped under :test, like every production fragment" do
      {search, _} = search_config(%{"SEARCH_SEMANTIC_MAX_DISTANCE" => "0.39"}, :test)
      refute Keyword.has_key?(search, :semantic_max_distance)
    end
  end

  describe "KILN_AUDIT_ANCHORS_ENABLED (#356/#611)" do
    # The master switch: `Chain.extend/2` requires this AND every_write, so
    # before this variable existed there was no runtime way back once the
    # compiled default was flipped off — a documented "no rebuild needed" kill
    # switch that in fact needed one (#611).
    defp anchors_enabled(value, env \\ :prod) do
      {config, stderr} = eval_io(%{"KILN_AUDIT_ANCHORS_ENABLED" => value}, env)

      written =
        case get_in(config, [:kiln_cms, :audit_anchors_enabled]) do
          nil -> :not_written
          bool -> bool
        end

      {written, stderr}
    end

    test "on-spellings enable it, in any case and with surrounding space" do
      for value <- ["true", "TRUE", "True", " true ", "1", "yes", "YES", "on", "On"] do
        assert {true, _} = anchors_enabled(value), "expected #{inspect(value)} to enable it"
      end
    end

    test "off-spellings disable it, in any case" do
      for value <- ["false", "FALSE", "False", " off ", "0", "no", "NO", "OFF"] do
        assert {false, _} = anchors_enabled(value), "expected #{inspect(value)} to disable it"
      end
    end

    test "unset writes nothing, leaving the compiled default (true) in force" do
      assert {:not_written, _} = anchors_enabled(nil)
    end

    test "an unrecognized value writes nothing and warns, instead of reading as on" do
      for value <- ["enabled", "y", "t", "True!", ~s("true"), "maybe"] do
        {written, stderr} = anchors_enabled(value)

        assert written == :not_written,
               "#{inspect(value)} must not be interpreted — it should keep the default"

        assert stderr =~ "KILN_AUDIT_ANCHORS_ENABLED is set to an unrecognized value",
               "#{inspect(value)} should warn rather than be silently swallowed"
      end
    end

    test "a recognized value warns about nothing" do
      {_written, stderr} = anchors_enabled("false")
      refute stderr =~ "KILN_AUDIT_ANCHORS_ENABLED is set to an unrecognized value"
    end

    test "the block is skipped under :test so the suite is deterministic" do
      assert {:not_written, _} = anchors_enabled("false", :test)
    end
  end

  describe "KILN_AUDIT_ANCHOR_EVERY_WRITE (#356/#605)" do
    # The flag decides whether every versioned write is signed and anchored, so
    # the direction it fails in matters. `:not_written` is distinct from a
    # written `false`: the former keeps whatever the compiled config (or a
    # project overlay) chose, the latter overrides it.
    defp anchor_every_write(value, env \\ :prod) do
      {config, stderr} = eval_io(%{"KILN_AUDIT_ANCHOR_EVERY_WRITE" => value}, env)

      written =
        case get_in(config, [:kiln_cms, :audit_anchor_every_write]) do
          nil -> :not_written
          bool -> bool
        end

      {written, stderr}
    end

    test "on-spellings enable it, in any case and with surrounding space" do
      for value <- ["true", "TRUE", "True", " true ", "1", "yes", "YES", "on", "On"] do
        assert {true, _} = anchor_every_write(value), "expected #{inspect(value)} to enable it"
      end
    end

    test "off-spellings disable it, in any case" do
      for value <- ["false", "FALSE", "False", " off ", "0", "no", "NO", "OFF"] do
        assert {false, _} = anchor_every_write(value), "expected #{inspect(value)} to disable it"
      end
    end

    test "unset writes nothing, leaving the compiled default in force" do
      assert {:not_written, _} = anchor_every_write(nil)
    end

    test "an unrecognized value writes nothing and warns, instead of reading as off" do
      # The regression this pins: a bare `!= ""` guard sent every typo to
      # `false`, silently disabling an audit trail a deployment had enabled.
      for value <- ["enabled", "y", "t", "True!", ~s("true"), "maybe"] do
        {written, stderr} = anchor_every_write(value)

        assert written == :not_written,
               "#{inspect(value)} must not be interpreted — it should keep the default"

        # Named, not just "unrecognized value": this evaluates the whole
        # runtime.exs, and the sibling KILN_PROVENANCE_ENABLED block emits the
        # same phrase — so a garbage value exported for that var would otherwise
        # satisfy this assertion, or fail the one below.
        assert stderr =~ "KILN_AUDIT_ANCHOR_EVERY_WRITE is set to an unrecognized value",
               "#{inspect(value)} should warn rather than be silently swallowed"
      end
    end

    test "a recognized value warns about nothing" do
      {_written, stderr} = anchor_every_write("true")
      refute stderr =~ "KILN_AUDIT_ANCHOR_EVERY_WRITE is set to an unrecognized value"
    end

    test "the block is skipped under :test so the suite is deterministic" do
      # The var is advertised in .env.example; a developer exporting it must not
      # change how the governance tests behave.
      assert {:not_written, _} = anchor_every_write("true", :test)
    end
  end

  # #634. The stderr line above is the only signal an operator gets that a flag
  # did not take effect, and in a release it reaches container stdout and nothing
  # else. These pin the handoff that lets `KilnCMS.Application` replay it through
  # `Logger` — the end-to-end half of `KilnCMS.Config.EnvTest`'s unit coverage,
  # through the real `Config.Reader` path a release actually takes.
  # #1009: four variables had each hand-rolled `Integer.parse` + a positivity
  # check + an `IO.warn`. Only one of the four had any test at all, which is how
  # they were free to disagree — and none of the four registered with the
  # collector, so a mistyped count warned on container stdout and reached
  # neither Logger nor Sentry (#634). These pin all four through the real file.
  describe "positive-integer variables (#1009)" do
    @counts [
      {"KILN_READING_TIME_WPM", [:kiln_cms, :reading_time_wpm]},
      {"KILN_ANALYTICS_LOW_COUNT_THRESHOLD",
       [:kiln_cms, :analytics_referrers, :low_count_threshold]},
      {"BACKUP_KEEP_DAYS", [:kiln_cms, KilnCMS.Backups, :keep_days]},
      {"BACKUP_STALE_AFTER_HOURS", [:kiln_cms, KilnCMS.Backups, :stale_after_hours]},
      {"KILN_EXPERIMENTS_STICKY_DAYS", [:kiln_cms, KilnCMS.Experiments, :sticky_max_age_days]}
    ]

    test "each reads a positive integer, and trims" do
      for {var, path} <- @counts do
        assert get_in(eval(%{var => " 7 "}), path) == 7,
               "#{var} did not read a positive integer through the shared reader"
      end
    end

    test "zero and unparseable values are refused by every one of them" do
      # The four used to differ here in principle — this is the assertion that
      # keeps a fifth call site, or an edit to one of these four, from drifting.
      for {var, path} <- @counts, value <- ["0", "-1", "seven", "7 days"] do
        {config, stderr} = eval_io(%{var => value}, :prod)

        refute get_in(config, path) == 0
        assert stderr =~ var, "#{var}=#{inspect(value)} was swallowed without a warning"
        assert stderr =~ "not a positive integer"
      end
    end

    test "a refused count reaches :config_warnings, tagged as a count" do
      # This is the part that did not work before: the hand-rolled `IO.warn`
      # wrote to stderr and stopped there, so the #634 replay — the only path to
      # Logger and Sentry — never saw a mistyped count.
      for {var, _path} <- @counts do
        assert {^var, "7 days", :positive_integer} =
                 %{var => "7 days"}
                 |> eval(:prod)
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.find(&(elem(&1, 0) == var)),
               "#{var} did not reach the :config_warnings handoff"
      end
    end

    test "the backup counts keep their documented defaults when refused" do
      # `BACKUP_KEEP_DAYS=0` read literally would delete every backup it had
      # just taken; falling back to 14 is the entire point of refusing it.
      {config, _stderr} = eval_io(%{"BACKUP_KEEP_DAYS" => "0"}, :prod)
      assert get_in(config, [:kiln_cms, KilnCMS.Backups, :keep_days]) == 14

      {config, _stderr} = eval_io(%{"BACKUP_STALE_AFTER_HOURS" => "nope"}, :prod)
      assert get_in(config, [:kiln_cms, KilnCMS.Backups, :stale_after_hours]) == 36
    end

    test "blank reads as unset for every one of them, silently" do
      for {var, _path} <- @counts do
        {config, stderr} = eval_io(%{var => ""}, :prod)

        refute stderr =~ var
        assert get_in(config, [:kiln_cms, :config_warnings]) == []
      end
    end
  end

  describe "BACKUP_LOCK_WAIT_SECONDS (#2844)" do
    @lock_path [:kiln_cms, KilnCMS.Backups, :lock_wait_ms]

    test "is read in seconds and stored in milliseconds" do
      assert get_in(eval(%{"BACKUP_LOCK_WAIT_SECONDS" => " 30 "}), @lock_path) == 30_000
      assert get_in(eval(%{"BACKUP_LOCK_WAIT_SECONDS" => "1"}), @lock_path) == 1000
      assert get_in(eval(%{"BACKUP_LOCK_WAIT_SECONDS" => "3600"}), @lock_path) == 3_600_000
    end

    test "unset or blank writes nothing, so the 600 s default stands, silently" do
      for value <- [nil, "", "  "] do
        {config, stderr} = eval_io(%{"BACKUP_LOCK_WAIT_SECONDS" => value}, :prod)
        assert get_in(config, @lock_path) == nil
        refute stderr =~ "BACKUP_LOCK_WAIT_SECONDS"
      end
    end

    test "0, out of range or unparseable values keep the default and warn naming the range" do
      for value <- ["0", "-5", "3601", "abc", "1.5", "10s"] do
        {config, stderr} = eval_io(%{"BACKUP_LOCK_WAIT_SECONDS" => value}, :prod)

        assert get_in(config, @lock_path) == nil,
               "BACKUP_LOCK_WAIT_SECONDS=#{inspect(value)} must be refused, not clamped"

        assert stderr =~ "from 1 to 3600"

        assert {"BACKUP_LOCK_WAIT_SECONDS", ^value, {:integer_in, 1, 3600}} =
                 config
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.find(&(elem(&1, 0) == "BACKUP_LOCK_WAIT_SECONDS"))
      end
    end
  end

  describe "BACKUP_RCLONE_REMOTE_PRUNE (#2950)" do
    @remote_prune_path [:kiln_cms, KilnCMS.Backups, :rclone_remote_prune]

    test "unset or blank is off: the app never prunes the env remote unasked" do
      for value <- [nil, "", "  "] do
        {config, stderr} = eval_io(%{"BACKUP_RCLONE_REMOTE_PRUNE" => value}, :prod)
        assert get_in(config, @remote_prune_path) == false
        refute stderr =~ "BACKUP_RCLONE_REMOTE_PRUNE"
      end
    end

    test "an on-spelling turns it on, an off-spelling keeps it off" do
      for value <- ["true", "1", "yes", "on"] do
        assert get_in(eval(%{"BACKUP_RCLONE_REMOTE_PRUNE" => value}), @remote_prune_path) == true
      end

      for value <- ["false", "0", "no", "off"] do
        assert get_in(eval(%{"BACKUP_RCLONE_REMOTE_PRUNE" => value}), @remote_prune_path) ==
                 false
      end
    end

    test "an unrecognized value keeps it off and warns" do
      {config, stderr} = eval_io(%{"BACKUP_RCLONE_REMOTE_PRUNE" => "prune"}, :prod)
      assert get_in(config, @remote_prune_path) == false
      assert stderr =~ "BACKUP_RCLONE_REMOTE_PRUNE"
    end
  end

  describe "media archive parts and exclusions (#2218)" do
    @part_path [:kiln_cms, KilnCMS.Backups, :media_part_bytes]
    @exclude_path [:kiln_cms, KilnCMS.Backups, :media_exclude]

    test "BACKUP_MEDIA_PART_MB is read in MB and stored in bytes" do
      assert get_in(eval(%{"BACKUP_MEDIA_PART_MB" => " 64 "}), @part_path) == 64 * 1_048_576
      assert get_in(eval(%{"BACKUP_MEDIA_PART_MB" => "16"}), @part_path) == 16 * 1_048_576
      assert get_in(eval(%{"BACKUP_MEDIA_PART_MB" => "10240"}), @part_path) == 10_240 * 1_048_576
    end

    test "unset or blank writes nothing, so the 400 MB default stands, silently" do
      for value <- [nil, "", "  "] do
        {config, stderr} = eval_io(%{"BACKUP_MEDIA_PART_MB" => value}, :prod)
        assert get_in(config, @part_path) == nil
        refute stderr =~ "BACKUP_MEDIA_PART_MB"
      end
    end

    test "out of range or unparseable values keep the default and warn naming the range" do
      for value <- ["0", "5", "15", "10241", "999999", "seven", "3.5", "64 MB"] do
        {config, stderr} = eval_io(%{"BACKUP_MEDIA_PART_MB" => value}, :prod)

        assert get_in(config, @part_path) == nil,
               "BACKUP_MEDIA_PART_MB=#{inspect(value)} must be refused, not clamped"

        assert stderr =~ "BACKUP_MEDIA_PART_MB"
        assert stderr =~ "from 16 to 10240"

        assert {"BACKUP_MEDIA_PART_MB", ^value, {:integer_in, 16, 10_240}} =
                 config
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.find(&(elem(&1, 0) == "BACKUP_MEDIA_PART_MB"))
      end
    end

    test "BACKUP_MEDIA_EXCLUDE splits on commas, trims and drops blanks" do
      assert get_in(eval(%{"BACKUP_MEDIA_EXCLUDE" => " tmp/** , ,cache/*.bin,"}), @exclude_path) ==
               ["tmp/**", "cache/*.bin"]
    end

    test "BACKUP_MEDIA_EXCLUDE unset, blank or only separators leaves exclusions off" do
      for value <- [nil, "", "  ", " , ,"] do
        assert get_in(eval(%{"BACKUP_MEDIA_EXCLUDE" => value}), @exclude_path) == nil
      end
    end
  end

  # #2231: the Settings tab says where each backup value came from. Recording it
  # must not change a value, a boot warning or a `:config_warnings` entry: each
  # variable is still read once, by the same reader.
  describe "backup setting sources (#2231)" do
    @backup_sources [:kiln_cms, KilnCMS.Backups, :sources]
    @before_sources [:kiln_cms, KilnCMS.Backups.Before, :sources]

    @backup_rows ~w(BACKUP_ENABLED BACKUP_DIR BACKUP_KEEP_DAYS BACKUP_STALE_AFTER_HOURS
                    BACKUP_MEDIA_PART_MB BACKUP_LOCK_WAIT_SECONDS BACKUP_MEDIA_EXCLUDE
                    BACKUP_RCLONE_REMOTE BACKUP_RCLONE_REMOTE_PRUNE BACKUP_FREE_SPACE_CHECK)
    @before_rows ~w(BACKUP_BEFORE_MIGRATE BACKUP_BEFORE_MIGRATE_REUSE_MINUTES
                    BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES BACKUP_BEFORE_ALLOW_FAILURE
                    BACKUP_BEFORE_EMPTY_TRASH BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES
                    BACKUP_BEFORE_DELETE_FORM BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES)

    @good %{
      "BACKUP_ENABLED" => "false",
      "BACKUP_DIR" => "/srv/backups",
      "BACKUP_KEEP_DAYS" => "7",
      "BACKUP_STALE_AFTER_HOURS" => "48",
      "BACKUP_MEDIA_PART_MB" => "64",
      "BACKUP_LOCK_WAIT_SECONDS" => "30",
      "BACKUP_MEDIA_EXCLUDE" => "tmp/**",
      "BACKUP_RCLONE_REMOTE" => "r2:bucket",
      "BACKUP_RCLONE_REMOTE_PRUNE" => "yes",
      "BACKUP_FREE_SPACE_CHECK" => "off",
      "BACKUP_BEFORE_MIGRATE" => "no",
      "BACKUP_BEFORE_MIGRATE_REUSE_MINUTES" => "0",
      "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES" => "5",
      "BACKUP_BEFORE_ALLOW_FAILURE" => "migrate",
      "BACKUP_BEFORE_EMPTY_TRASH" => "no",
      "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES" => "0",
      "BACKUP_BEFORE_DELETE_FORM" => "off",
      "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES" => "30"
    }

    # Every variable that has a reader that can refuse, set to something it
    # refuses.
    @refused %{
      "BACKUP_ENABLED" => "nah",
      "BACKUP_KEEP_DAYS" => "0",
      "BACKUP_STALE_AFTER_HOURS" => "soon",
      "BACKUP_MEDIA_PART_MB" => "1",
      "BACKUP_LOCK_WAIT_SECONDS" => "0",
      "BACKUP_RCLONE_REMOTE_PRUNE" => "prune",
      "BACKUP_FREE_SPACE_CHECK" => "maybe",
      "BACKUP_BEFORE_MIGRATE" => "perhaps",
      "BACKUP_BEFORE_MIGRATE_REUSE_MINUTES" => "-1",
      "BACKUP_BEFORE_MIGRATE_TIMEOUT_MINUTES" => "0",
      "BACKUP_BEFORE_ALLOW_FAILURE" => "migrate,bogus",
      "BACKUP_BEFORE_EMPTY_TRASH" => "sometimes",
      "BACKUP_BEFORE_EMPTY_TRASH_REUSE_MINUTES" => "1441",
      "BACKUP_BEFORE_DELETE_FORM" => "unsure",
      "BACKUP_BEFORE_DELETE_FORM_REUSE_MINUTES" => "-3"
    }

    defp sources(config),
      do: Map.merge(get_in(config, @backup_sources), get_in(config, @before_sources))

    test "unset or blank is the default for every row, silently" do
      for vars <- [%{}, Map.new(@backup_rows ++ @before_rows, &{&1, "  "})] do
        {config, stderr} = eval_io(vars, :prod)

        assert sources(config) == Map.new(@backup_rows ++ @before_rows, &{&1, :default})
        refute stderr =~ "BACKUP_"
      end
    end

    test "a value the reader used is the environment's" do
      config = eval(@good)

      assert sources(config) == Map.new(@backup_rows ++ @before_rows, &{&1, :env})
      # The values themselves, unchanged by the recording.
      assert get_in(config, [:kiln_cms, KilnCMS.Backups, :keep_days]) == 7
      assert get_in(config, [:kiln_cms, KilnCMS.Backups, :media_exclude]) == ["tmp/**"]
      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before, :migrate]) == false
      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before, :empty_trash]) == false
      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before, :delete_form]) == false
      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before, :empty_trash_reuse_minutes]) == 0
      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before, :delete_form_reuse_minutes]) == 30
    end

    test "a refused value is :refused, never its raw text, and still warns exactly once" do
      {config, stderr} = eval_io(@refused, :prod)
      sources = sources(config)

      for {var, raw} <- @refused do
        assert sources[var] == :refused, var
        refute inspect(sources) =~ raw

        # Read once: one stderr line and one :config_warnings entry each, as
        # before the sources were recorded.
        assert length(String.split(stderr, "warning: #{var} is set to")) == 2,
               "#{var} warned other than once"

        assert [{^var, ^raw, _expected}] =
                 config
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.filter(&(elem(&1, 0) == var))
      end

      assert length(get_in(config, [:kiln_cms, :config_warnings])) == map_size(@refused)

      # The defaults stand.
      backups = get_in(config, [:kiln_cms, KilnCMS.Backups])
      assert backups[:enabled] == true
      assert backups[:keep_days] == 14
      assert backups[:stale_after_hours] == 36
      assert backups[:rclone_remote_prune] == false
      assert backups[:free_space_check] == true

      assert get_in(config, [:kiln_cms, KilnCMS.Backups.Before]) |> Keyword.delete(:sources) ==
               [migrate: true, empty_trash: true, delete_form: true]
    end

    test "only separators in BACKUP_MEDIA_EXCLUDE is the default, not the environment's" do
      config = eval(%{"BACKUP_MEDIA_EXCLUDE" => " , "})

      assert get_in(config, @backup_sources)["BACKUP_MEDIA_EXCLUDE"] == :default
      assert get_in(config, [:kiln_cms, KilnCMS.Backups, :media_exclude]) == nil
    end

    test "BACKUP_DATABASE_URL has no source, and a set remote is only :env" do
      config =
        eval(%{
          "BACKUP_DATABASE_URL" => "ecto://u:hunter2@db/kiln",
          "BACKUP_RCLONE_REMOTE" => ":s3,secret_access_key=hunter2:bucket"
        })

      sources = sources(config)
      refute Map.has_key?(sources, "BACKUP_DATABASE_URL")
      assert sources["BACKUP_RCLONE_REMOTE"] == :env
      refute inspect(sources) =~ "hunter2"
    end
  end

  # #1089: this used to be validated only in `KilnCMS.Branding`, whose rejection
  # is a bare `Logger.warning` — dropped by `Sentry.LoggerHandler`'s defaults, so
  # container stdout and nowhere else, for a value that changes what every page
  # looks like.
  describe "BRAND_PRIMARY_COLOR (#48, #1089)" do
    defp brand_color(value),
      do:
        %{"BRAND_PRIMARY_COLOR" => value}
        |> eval()
        |> get_in([:kiln_cms, :branding, :primary_color])

    test "a hex colour is written, normalized to the canonical form" do
      # Shorthand expansion and downcasing happen once here rather than on every
      # render, and mean the value echoed back on a later warning matches what
      # the theme tokens were built from.
      assert brand_color("#1d4ed8") == "#1d4ed8"
      assert brand_color("#1D4ED8") == "#1d4ed8"
      assert brand_color("#1d4") == "#11dd44"
    end

    test "unset and blank write nothing and warn about nothing" do
      for value <- [nil, "", "   "] do
        {config, stderr} = eval_io(%{"BRAND_PRIMARY_COLOR" => value}, :prod)

        assert get_in(config, [:kiln_cms, :branding, :primary_color]) == nil
        refute stderr =~ "BRAND_PRIMARY_COLOR"

        # Scoped to this variable rather than asserting the whole collector is
        # empty: the list is shared with every other variable runtime.exs reads
        # under :prod, so a future default that records a warning would fail
        # this case with a message pointing at branding.
        refute Enum.any?(
                 get_in(config, [:kiln_cms, :config_warnings]),
                 &match?({"BRAND_PRIMARY_COLOR", _, _}, &1)
               )
      end
    end

    test "a value that is not a hex colour is dropped, warned about, and COLLECTED" do
      # The collection is the point of #1089 — a stderr line alone is the
      # failure mode #634 exists to close.
      for value <- ["blue", "1d4ed8", "#12345", "#1d4ed8; content:", "rgb(1,2,3)"] do
        {config, stderr} = eval_io(%{"BRAND_PRIMARY_COLOR" => value}, :prod)

        assert get_in(config, [:kiln_cms, :branding, :primary_color]) == nil,
               "#{inspect(value)} must not reach the theme tokens"

        assert stderr =~ "BRAND_PRIMARY_COLOR"

        assert {"BRAND_PRIMARY_COLOR", value, {:expected, "a hex colour such as #1d4ed8 or #1d4"}} in get_in(
                 config,
                 [:kiln_cms, :config_warnings]
               )
      end
    end

    test "the collected value is what the operator typed, not a trimmed form" do
      {config, _stderr} = eval_io(%{"BRAND_PRIMARY_COLOR" => "  blue  "}, :prod)

      assert {"BRAND_PRIMARY_COLOR", "  blue  ", _} =
               config
               |> get_in([:kiln_cms, :config_warnings])
               |> Enum.find(&match?({"BRAND_PRIMARY_COLOR", _, _}, &1))
    end
  end

  describe "KILN_DEMO_RESET (docs/demo-mode.md)" do
    defp demo_config(config) do
      %{
        demo: get_in(config, [:kiln_cms, KilnCMS.Demo]),
        cron: get_in(config, [:kiln_cms, :demo_reset_cron]),
        mailer: get_in(config, [:kiln_cms, KilnCMS.Mailer, :adapter]),
        federation: get_in(config, [:kiln_cms, KilnCMS.Federation, :enabled])
      }
    end

    test "unset leaves demo mode off and everything else alone" do
      assert demo_config(eval(%{})) == %{demo: nil, cron: nil, mailer: nil, federation: nil}
    end

    test "`true` is not the sentinel: off, and the rejection is collected" do
      config = eval(%{"KILN_DEMO_RESET" => "true"})

      assert demo_config(config) == %{demo: nil, cron: nil, mailer: nil, federation: nil}

      assert config
             |> get_in([:kiln_cms, :config_warnings])
             |> Enum.filter(&match?({"KILN_DEMO_RESET", _, _}, &1)) ==
               [{"KILN_DEMO_RESET", "true", {:one_of, ["confirm"]}}]
    end

    test "`confirm` enables it hourly, with mail and federation inert" do
      config = eval(%{"KILN_DEMO_RESET" => " Confirm ", "KILN_FEDERATION_ENABLED" => "true"})

      assert demo_config(config) == %{
               demo: [enabled: true],
               cron: "0 * * * *",
               mailer: Swoosh.Adapters.Logger,
               federation: false
             }
    end

    test "a schedule and a snapshot path are taken as given" do
      config =
        eval(%{
          "KILN_DEMO_RESET" => "confirm",
          "KILN_DEMO_RESET_CRON" => "*/30 * * * *",
          "KILN_DEMO_GOLDEN_PATH" => " /data/demo/golden.dump "
        })

      assert demo_config(config).demo == [enabled: true, golden_path: "/data/demo/golden.dump"]
      assert demo_config(config).cron == "*/30 * * * *"
    end

    test "a blank schedule is unset — hourly — not off" do
      config = eval(%{"KILN_DEMO_RESET" => "confirm", "KILN_DEMO_RESET_CRON" => "  "})

      assert demo_config(config).cron == "0 * * * *"
    end

    test "is never read under :test" do
      config = eval(%{"KILN_DEMO_RESET" => "confirm"}, :test)

      assert demo_config(config).demo == nil
      assert demo_config(config).cron == nil
    end
  end

  describe "KILN_MEDIA_ROOT (#1529)" do
    defp local_storage(config), do: get_in(config, [:kiln_cms, KilnCMS.Storage.Local])
    defp backup_media_dir(config), do: get_in(config, [:kiln_cms, KilnCMS.Backups, :media_dir])

    @s3 %{
      "S3_BUCKET" => "media",
      "S3_PUBLIC_BASE_URL" => "https://cdn.example.com",
      "AWS_ACCESS_KEY_ID" => "id",
      "AWS_SECRET_ACCESS_KEY" => "secret"
    }

    test "points the Local adapter at <root>/public and <root>/private" do
      config = eval(%{"KILN_MEDIA_ROOT" => "/app/media/"})

      assert local_storage(config)[:root] == "/app/media/public"
      assert local_storage(config)[:private_root] == "/app/media/private"
    end

    test "is what the in-app backup archives, unless MEDIA_DIR says otherwise" do
      # One volume, one path stated once: the backup must archive the directory
      # the adapter writes to — the whole root, so private blobs come too.
      assert backup_media_dir(eval(%{"KILN_MEDIA_ROOT" => "/app/media"})) == "/app/media"

      assert backup_media_dir(eval(%{"KILN_MEDIA_ROOT" => "/app/media", "MEDIA_DIR" => "/srv/m"})) ==
               "/srv/m"
    end

    test "unset or blank leaves the adapter on its priv/uploads default" do
      for value <- [nil, "", "  "] do
        config = eval(%{"KILN_MEDIA_ROOT" => value})

        assert local_storage(config) == nil
        assert backup_media_dir(config) == nil
      end
    end

    test "is ignored under S3 — no Local config, and no media backup of an empty dir" do
      config = eval(Map.put(@s3, "KILN_MEDIA_ROOT", "/app/media"))

      assert get_in(config, [:kiln_cms, KilnCMS.Storage, :adapter]) == KilnCMS.Storage.S3
      assert local_storage(config) == nil
      assert backup_media_dir(config) == nil
    end

    test "a relative path is refused, warned about and COLLECTED" do
      # Relative to the release's cwd — somewhere nobody chose.
      {config, stderr} = eval_io(%{"KILN_MEDIA_ROOT" => "media"}, :prod)

      assert local_storage(config) == nil
      assert backup_media_dir(config) == nil
      assert stderr =~ "KILN_MEDIA_ROOT"

      assert {"KILN_MEDIA_ROOT", "media", {:expected, "an absolute path, such as /app/media"}} in get_in(
               config,
               [:kiln_cms, :config_warnings]
             )
    end
  end

  describe "OTEL_EXPORTER_OTLP_ENDPOINT" do
    test "unset leaves tracing off and the processors alone" do
      config = eval(%{})
      refute get_in(config, [:kiln_cms, :otel_enabled])
      assert get_in(config, [:opentelemetry, :processors]) == nil
    end

    test "set, the redacting span processor runs first and span_processor stays unset" do
      config = eval(%{"OTEL_EXPORTER_OTLP_ENDPOINT" => "http://collector:4318"})
      otel = Keyword.fetch!(config, :opentelemetry)

      assert get_in(config, [:kiln_cms, :otel_enabled]) == true

      assert Keyword.fetch!(otel, :processors) == [
               {KilnCMSWeb.RedactingSpanProcessor, %{}},
               {:otel_batch_processor, %{}}
             ]

      refute Keyword.has_key?(otel, :span_processor)
      assert KilnCMS.Config.Redaction.otel_problem(true, otel) == nil
    end
  end

  describe "KILN_METRICS_* (#1362)" do
    # Each variable writes only when set to something readable, so the compiled
    # defaults in config/config.exs (off, 9568, loopback, no token) stand
    # otherwise — the exporter must never switch itself on, or widen its bind,
    # from a value nobody could read.
    defp metrics_config(vars) do
      {config, stderr} = eval_io(vars, :prod)
      {get_in(config, [:kiln_cms, KilnCMSWeb.Metrics]) || [], stderr}
    end

    test "unset writes nothing" do
      assert {[], _stderr} = metrics_config(%{})
    end

    test "on-spellings enable the exporter, off-spellings disable it" do
      for value <- ["true", "ON", " 1 "] do
        assert {[enabled: true], _} = metrics_config(%{"KILN_METRICS_ENABLED" => value})
      end

      assert {[enabled: false], _} = metrics_config(%{"KILN_METRICS_ENABLED" => "false"})
    end

    test "an unrecognized KILN_METRICS_ENABLED leaves it off and warns" do
      assert {[], stderr} = metrics_config(%{"KILN_METRICS_ENABLED" => "yes please"})
      assert stderr =~ "KILN_METRICS_ENABLED is set to"
    end

    test "the port is a positive integer or the default" do
      assert {[port: 9100], _} = metrics_config(%{"KILN_METRICS_PORT" => "9100"})

      assert {[], stderr} = metrics_config(%{"KILN_METRICS_PORT" => "http"})
      assert stderr =~ "KILN_METRICS_PORT is set to"
    end

    test "the bind is loopback or all, and anything else keeps loopback" do
      assert {[bind: :all], _} = metrics_config(%{"KILN_METRICS_BIND" => "All"})
      assert {[bind: :loopback], _} = metrics_config(%{"KILN_METRICS_BIND" => "loopback"})

      # An address is not a choice this reads — guessing at it could widen the
      # bind, so it keeps the default and says so.
      assert {[], stderr} = metrics_config(%{"KILN_METRICS_BIND" => "0.0.0.0"})
      assert stderr =~ "KILN_METRICS_BIND is set to"
    end

    test "a token is trimmed, and a blank one is unset rather than an empty secret" do
      assert {[token: "s3cret"], _} = metrics_config(%{"KILN_METRICS_TOKEN" => " s3cret\n"})

      for value <- ["", "  "] do
        assert {[], _} = metrics_config(%{"KILN_METRICS_TOKEN" => value})
      end
    end
  end

  # These four were a bare `String.to_integer`, so `PORT=` — what compose
  # passes through for a variable the host never set — or `POOL_SIZE=" 20"`
  # crashed boot with an ArgumentError instead of keeping the default (#2728).
  describe "PORT, POOL_SIZE, SMTP_PORT and S3_ENDPOINT_PORT (#2728)" do
    @s3_endpoint %{
      "S3_BUCKET" => "media",
      "S3_PUBLIC_BASE_URL" => "https://cdn.example.com",
      "AWS_ACCESS_KEY_ID" => "id",
      "AWS_SECRET_ACCESS_KEY" => "secret",
      "S3_ENDPOINT_HOST" => "minio.internal"
    }

    # {variable, extra vars its branch needs, path to the value, default, range}
    @integer_vars [
      {"PORT", %{}, [:kiln_cms, KilnCMSWeb.Endpoint, :http, :port], 4000,
       {:integer_in, 1, 65_535}},
      {"POOL_SIZE", %{}, [:kiln_cms, KilnCMS.Repo, :pool_size], 10, :positive_integer},
      {"SMTP_PORT", %{"MAIL_MODE" => "smtp", "SMTP_HOST" => "smtp.example.com"},
       [:kiln_cms, KilnCMS.Mailer, :port], 587, {:integer_in, 1, 65_535}},
      {"S3_ENDPOINT_PORT", @s3_endpoint, [:ex_aws, :s3, :port], 443, {:integer_in, 1, 65_535}}
    ]

    test "a set value is read, and whitespace padding is trimmed" do
      for {var, base, path, _default, _expected} <- @integer_vars,
          value <- ["25", " 25 ", "25\n"] do
        {config, stderr} = eval_io(Map.put(base, var, value), :prod)

        assert get_in(config, path) == 25, "#{var}=#{inspect(value)} was not read as 25"
        refute stderr =~ var
      end
    end

    test "unset or blank keeps the default, silently" do
      for {var, base, path, default, _expected} <- @integer_vars, value <- [nil, "", "   "] do
        {config, stderr} = eval_io(Map.put(base, var, value), :prod)

        assert get_in(config, path) == default,
               "#{var}=#{inspect(value)} did not keep the default #{default}"

        refute stderr =~ var
      end
    end

    test "garbage keeps the default and warns, through :config_warnings" do
      for {var, base, path, default, expected} <- @integer_vars,
          value <- ["http", "4000abc", "1.5", "0", "-1"] do
        {config, stderr} = eval_io(Map.put(base, var, value), :prod)

        assert get_in(config, path) == default,
               "#{var}=#{inspect(value)} must keep the default #{default}"

        assert stderr =~ "#{var} is set to"

        assert {^var, ^value, ^expected} =
                 config
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.find(&(elem(&1, 0) == var))
      end
    end

    test "a port past 65535 is refused by name rather than handed to the listener" do
      for {var, base, path, default, {:integer_in, 1, 65_535}} <- @integer_vars do
        {config, stderr} = eval_io(Map.put(base, var, "80800"), :prod)

        assert get_in(config, path) == default
        assert stderr =~ "#{var} is set to"
      end
    end

    test "PORT is read the same way outside :prod" do
      path = [:kiln_cms, KilnCMSWeb.Endpoint, :http, :port]

      assert get_in(eval(%{"PORT" => " 4100 "}, :dev), path) == 4100
      assert get_in(eval(%{"PORT" => ""}, :dev), path) == 4000
    end
  end

  describe ":config_warnings handoff (#634)" do
    defp config_warnings(vars, env \\ :prod),
      do: vars |> eval(env) |> get_in([:kiln_cms, :config_warnings])

    test "an unrecognized value is carried out of runtime.exs, not just warned about" do
      warnings = config_warnings(%{"DATABASE_SSL" => "enabled"})

      assert {"DATABASE_SSL", "enabled", :boolean} in warnings
    end

    test "the raw value survives, not the normalized form" do
      # Same reason the stderr line quotes it: the trimming and downcasing are
      # what caused the mismatch, so the normalized string is the one the
      # operator cannot find in their compose file.
      assert {"DATABASE_SSL", " Enabled ", :boolean} in config_warnings(%{
               "DATABASE_SSL" => " Enabled "
             })
    end

    test "several bad values are all carried, not just the first" do
      warnings =
        config_warnings(%{"DATABASE_SSL" => "enabled", "VISUAL_EDITING_ENABLED" => "ture"})

      assert {"DATABASE_SSL", "enabled", :boolean} in warnings
      assert {"VISUAL_EDITING_ENABLED", "ture", :boolean} in warnings
    end

    test "a clean boot writes an empty list, not nil" do
      # `KilnCMS.Application` defaults to `[]`, but writing the key
      # unconditionally is what stops `Config`'s deep merge leaving a previous
      # evaluation's list in place on the config-provider path.
      assert config_warnings(%{"DATABASE_SSL" => "true"}) == []
    end

    test "a second evaluation in the same process does not inherit the first's warnings" do
      # `Config.Reader.read!/2` runs in the calling process, so the collector
      # would otherwise accumulate across evaluations and report a variable the
      # operator never set on this pass. `take_collected/0` drains for this.
      assert {"DATABASE_SSL", "enabled", :boolean} in config_warnings(%{
               "DATABASE_SSL" => "enabled"
             })

      assert config_warnings(%{"DATABASE_SSL" => "true"}) == []
    end

    test "it is written in :test too, so a dev boot reports the same way" do
      # `VISUAL_EDITING_ENABLED`, not `DATABASE_SSL`: the latter is only read
      # inside runtime.exs's `:prod` branch, so under `:test` there is nothing to
      # warn about and the assertion would pass for the wrong reason.
      assert {"VISUAL_EDITING_ENABLED", "ture", :boolean} in config_warnings(
               %{"VISUAL_EDITING_ENABLED" => "ture"},
               :test
             )
    end
  end

  describe "the public base URL (#1833)" do
    # Every absolute public link — sitemap, feeds, canonical tags, newsletter
    # confirmation emails — is built from this through `Tenant.base_url/1`.
    # Until #1833 no runtime fragment set it, so a release linked to
    # config.exs's `http://localhost:4000`.
    defp public_base_url(vars, env \\ :prod),
      do: vars |> eval(env) |> get_in([:kiln_cms, :public_base_url])

    test "a production boot derives it from PHX_HOST, as the endpoint's url: does" do
      config = eval(%{"PHX_HOST" => "cms.example.com"})

      assert get_in(config, [:kiln_cms, :public_base_url]) == "https://cms.example.com"
      # The endpoint it must agree with.
      assert get_in(config, [:kiln_cms, KilnCMSWeb.Endpoint, :url]) ==
               [host: "cms.example.com", port: 443, scheme: "https"]
    end

    test "PHX_HOST written as a URL still yields the bare origin" do
      assert public_base_url(%{"PHX_HOST" => "https://CMS.example.com/"}) ==
               "https://cms.example.com"
    end

    test "with PHX_HOST unset it follows the platform hostname, never localhost" do
      assert public_base_url(%{"RENDER_EXTERNAL_HOSTNAME" => "kiln.onrender.com"}) ==
               "https://kiln.onrender.com"

      refute public_base_url(%{}) =~ "localhost"
    end

    test "PUBLIC_BASE_URL overrides the derivation, normalized" do
      vars = %{"PHX_HOST" => "cms.example.com", "PUBLIC_BASE_URL" => "https://www.Example.org/"}
      assert public_base_url(vars) == "https://www.example.org"
    end

    test "PUBLIC_BASE_URL keeps a non-default port and an http scheme" do
      assert public_base_url(%{"PUBLIC_BASE_URL" => "http://intranet.example:8080"}) ==
               "http://intranet.example:8080"
    end

    test "a blank PUBLIC_BASE_URL counts as unset" do
      vars = %{"PHX_HOST" => "cms.example.com", "PUBLIC_BASE_URL" => "  "}
      assert public_base_url(vars) == "https://cms.example.com"
    end

    test "a PUBLIC_BASE_URL that is not a bare origin refuses to boot, naming it" do
      for bad <- [
            "cms.example.com",
            "ftp://cms.example.com",
            "https://cms.example.com/blog",
            "https://cms.example.com?x=1",
            "https://user:pw@cms.example.com",
            "https://"
          ] do
        assert_raise RuntimeError,
                     ~r/PUBLIC_BASE_URL does not give a usable public base URL/,
                     fn ->
                       eval(%{"PUBLIC_BASE_URL" => bad})
                     end
      end
    end

    test "dev and test keep config.exs's localhost value" do
      # Not written outside :prod — this reads runtime.exs alone, without
      # config.exs, so the key is simply absent from what it returns.
      assert public_base_url(%{"PUBLIC_BASE_URL" => "https://cms.example.com"}, :test) == nil
      assert Application.get_env(:kiln_cms, :public_base_url) == "http://localhost:4000"
    end
  end

  describe "BREACHED_PASSWORD_* (#2240)" do
    defp breach_config(vars, env \\ :prod),
      do:
        vars
        |> eval(env)
        |> get_in([:kiln_cms, KilnCMS.Accounts.BreachedPassword])
        |> Kernel.||([])

    test "unset writes nothing, leaving the check on with the :warn default" do
      assert breach_config(%{}) == []
    end

    test "BREACHED_PASSWORD_CHECK=false is the kill switch, in any spelling" do
      for value <- ["false", "FALSE", "0", "off", " no "] do
        assert breach_config(%{"BREACHED_PASSWORD_CHECK" => value})[:enabled] == false
      end
    end

    test "an explicit true, or a value it cannot read, never turns anything on or off" do
      assert breach_config(%{"BREACHED_PASSWORD_CHECK" => "true"})[:enabled] == nil

      {config, stderr} =
        eval_io(%{"BREACHED_PASSWORD_CHECK" => "maybe"}, :prod)

      assert get_in(config, [:kiln_cms, KilnCMS.Accounts.BreachedPassword]) in [nil, []]
      assert stderr =~ "BREACHED_PASSWORD_CHECK"
    end

    test "BREACHED_PASSWORD_POLICY sets the operator default" do
      for {value, policy} <- [{"off", :off}, {"WARN", :warn}, {" block ", :block}] do
        assert breach_config(%{"BREACHED_PASSWORD_POLICY" => value})[:default_policy] == policy
      end
    end

    test "an unrecognized policy keeps the default and warns" do
      {config, stderr} = eval_io(%{"BREACHED_PASSWORD_POLICY" => "strict"}, :prod)
      assert get_in(config, [:kiln_cms, KilnCMS.Accounts.BreachedPassword]) in [nil, []]
      assert stderr =~ "BREACHED_PASSWORD_POLICY"
    end

    test "the policy is not read in the test env, so an exported value cannot change the suite" do
      assert breach_config(%{"BREACHED_PASSWORD_POLICY" => "block"}, :test)[:default_policy] ==
               nil
    end
  end

  describe "KILN_BOT_BUDGET_*_PERCENT (#2243)" do
    @bot_budget_vars %{
      search_engine: "KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT",
      ai_crawler: "KILN_BOT_BUDGET_AI_CRAWLER_PERCENT",
      declared_bot: "KILN_BOT_BUDGET_DECLARED_BOT_PERCENT",
      empty: "KILN_BOT_BUDGET_EMPTY_UA_PERCENT"
    }

    defp bot_budgets(vars, env \\ :prod),
      do: vars |> eval(env) |> get_in([:kiln_cms, KilnCMSWeb.RateLimit, :delivery_classes])

    test "each variable sets its class, and only the ones set are written" do
      for {class, var} <- @bot_budget_vars do
        assert bot_budgets(%{var => " 400 "}) == %{class => 400}
      end

      assert bot_budgets(%{
               "KILN_BOT_BUDGET_SEARCH_ENGINE_PERCENT" => "1",
               "KILN_BOT_BUDGET_EMPTY_UA_PERCENT" => "1000"
             }) == %{search_engine: 1, empty: 1000}
    end

    test "unset or blank writes nothing, so the built-in defaults stand" do
      assert bot_budgets(%{}) == nil
      assert bot_budgets(%{"KILN_BOT_BUDGET_EMPTY_UA_PERCENT" => "  "}) == nil
    end

    test "0, a non-number, or more than 1000 keeps the default and warns" do
      for value <- ["0", "abc", "5000", "-5", "2.5"] do
        {config, stderr} = eval_io(%{"KILN_BOT_BUDGET_DECLARED_BOT_PERCENT" => value}, :prod)

        assert get_in(config, [:kiln_cms, KilnCMSWeb.RateLimit, :delivery_classes]) == nil,
               "#{inspect(value)} must be refused, not clamped"

        assert stderr =~ "KILN_BOT_BUDGET_DECLARED_BOT_PERCENT"

        assert {"KILN_BOT_BUDGET_DECLARED_BOT_PERCENT", ^value, {:integer_in, 1, 1000}} =
                 config
                 |> get_in([:kiln_cms, :config_warnings])
                 |> Enum.find(&(elem(&1, 0) == "KILN_BOT_BUDGET_DECLARED_BOT_PERCENT"))
      end
    end

    test "nothing is written in the test env, so an exported value cannot change the suite" do
      assert bot_budgets(%{"KILN_BOT_BUDGET_EMPTY_UA_PERCENT" => "5"}, :test) == nil
    end
  end

  describe "KILN_CRAWLER_VERIFICATION (#2254)" do
    defp crawler_verification(vars, env \\ :prod) do
      vars
      |> eval(env)
      |> get_in([:kiln_cms, KilnCMS.CrawlerVerification, :enabled])
    end

    test "unset or blank writes nothing, so verification stays on" do
      assert crawler_verification(%{}) == nil
      assert crawler_verification(%{"KILN_CRAWLER_VERIFICATION" => "  "}) == nil
    end

    test "an off-spelling turns it off" do
      for value <- ["false", "False", "0", "no", "off"] do
        assert crawler_verification(%{"KILN_CRAWLER_VERIFICATION" => value}) == false
      end
    end

    test "an on-spelling writes on" do
      assert crawler_verification(%{"KILN_CRAWLER_VERIFICATION" => "true"}) == true
    end

    test "an unrecognized value keeps the default and warns" do
      {config, stderr} = eval_io(%{"KILN_CRAWLER_VERIFICATION" => "enabled"}, :prod)

      assert get_in(config, [:kiln_cms, KilnCMS.CrawlerVerification, :enabled]) == nil
      assert stderr =~ "KILN_CRAWLER_VERIFICATION"
    end

    test "nothing is written in the test env, so an exported value cannot change the suite" do
      assert crawler_verification(%{"KILN_CRAWLER_VERIFICATION" => "false"}, :test) == nil
    end
  end

  describe "KILN_CRAWLER_RANGES (#2586)" do
    defp crawler_ranges(vars, env \\ :prod) do
      vars
      |> eval(env)
      |> get_in([:kiln_cms, KilnCMS.CrawlerVerification.Ranges, :enabled])
    end

    test "unset or blank writes nothing, so the lists stay on" do
      assert crawler_ranges(%{}) == nil
      assert crawler_ranges(%{"KILN_CRAWLER_RANGES" => "  "}) == nil
    end

    test "an off-spelling turns them off" do
      for value <- ["false", "False", "0", "no", "off"] do
        assert crawler_ranges(%{"KILN_CRAWLER_RANGES" => value}) == false
      end
    end

    test "an on-spelling writes on, which is how dev opts in" do
      assert crawler_ranges(%{"KILN_CRAWLER_RANGES" => "true"}) == true
      assert crawler_ranges(%{"KILN_CRAWLER_RANGES" => "true"}, :dev) == true
    end

    test "an unrecognized value keeps the default and warns" do
      {config, stderr} = eval_io(%{"KILN_CRAWLER_RANGES" => "enabled"}, :prod)

      assert get_in(config, [:kiln_cms, KilnCMS.CrawlerVerification.Ranges, :enabled]) == nil
      assert stderr =~ "KILN_CRAWLER_RANGES"
    end

    test "nothing is written in the test env, so an exported value cannot change the suite" do
      assert crawler_ranges(%{"KILN_CRAWLER_RANGES" => "false"}, :test) == nil
    end

    test "KILN_CRAWLER_RANGES_CRON sets the schedule, false included" do
      assert eval(%{"KILN_CRAWLER_RANGES_CRON" => "5 */4 * * *"})[:kiln_cms][:crawler_ranges_cron] ==
               "5 */4 * * *"

      assert eval(%{"KILN_CRAWLER_RANGES_CRON" => "false"})[:kiln_cms][:crawler_ranges_cron] ==
               "false"

      assert eval(%{})[:kiln_cms][:crawler_ranges_cron] == nil
    end
  end

  describe "KILN_PRIVATE_ARGS_SCRUB_CRON (#2992)" do
    test "sets the job-args scrub schedule, false included" do
      assert eval(%{"KILN_PRIVATE_ARGS_SCRUB_CRON" => "5 2 * * *"})[:kiln_cms][
               :private_args_scrub_cron
             ] == "5 2 * * *"

      assert eval(%{"KILN_PRIVATE_ARGS_SCRUB_CRON" => "false"})[:kiln_cms][
               :private_args_scrub_cron
             ] == "false"

      assert eval(%{})[:kiln_cms][:private_args_scrub_cron] == nil
    end
  end

  describe "KILN_FORM_RETENTION_CRON (#2265)" do
    test "sets the form entry retention schedule, false included" do
      assert eval(%{"KILN_FORM_RETENTION_CRON" => "5 2 * * *"})[:kiln_cms][:form_retention_cron] ==
               "5 2 * * *"

      assert eval(%{"KILN_FORM_RETENTION_CRON" => "false"})[:kiln_cms][:form_retention_cron] ==
               "false"

      assert eval(%{})[:kiln_cms][:form_retention_cron] == nil
    end
  end

  describe "KILN_REGISTRATION_EXPIRY_CRON (#2515)" do
    test "sets the registration expiry schedule, false included" do
      assert eval(%{"KILN_REGISTRATION_EXPIRY_CRON" => "5 2 * * *"})[:kiln_cms][
               :registration_expiry_cron
             ] == "5 2 * * *"

      assert eval(%{"KILN_REGISTRATION_EXPIRY_CRON" => "false"})[:kiln_cms][
               :registration_expiry_cron
             ] == "false"

      assert eval(%{})[:kiln_cms][:registration_expiry_cron] == nil
    end
  end

  describe "KILN_ADMIN_ALLOWLIST_LAPSE_CRON (#3941)" do
    test "sets the lapse sweep's schedule, false included" do
      assert eval(%{"KILN_ADMIN_ALLOWLIST_LAPSE_CRON" => "*/15 * * * *"})[:kiln_cms][
               :admin_allowlist_lapse_cron
             ] == "*/15 * * * *"

      assert eval(%{"KILN_ADMIN_ALLOWLIST_LAPSE_CRON" => "false"})[:kiln_cms][
               :admin_allowlist_lapse_cron
             ] == "false"

      assert eval(%{})[:kiln_cms][:admin_allowlist_lapse_cron] == nil
    end
  end
end
