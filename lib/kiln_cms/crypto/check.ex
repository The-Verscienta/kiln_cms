defmodule KilnCMS.Crypto.Check do
  @moduledoc """
  Tests each network link that carries health data for a hybrid
  post-quantum key exchange, from this node, against the real servers
  (#3820). `mix kiln.crypto.check` and `KilnCMS.Release.crypto_check/1` run
  it. It runs from an operator's shell, never from a page, because it opens
  connections to whatever the configuration names.

  `KilnCMS.Crypto.Capabilities` says what this node *can* offer. This module
  asks whether the other side of each link *accepts* it. Each probe offers
  the hybrid algorithm and nothing else, so a server that does not support
  it has to refuse the handshake:

    * **Site (inbound)**: TLS 1.3 to the site's own host on 443, offering only
      `x25519mlkem768`. This tests whatever terminates TLS in front of Kiln
      (a load balancer, a CDN, a reverse proxy), which is what visitors reach.
      Like a browser, it does not ask for TLS 1.3's optional
      middlebox-compatibility message, which some servers leave out (#4075).
    * **Postgres**: Postgres's own TLS request, then the same TLS handshake.
      It waits for that message exactly when Kiln's own connection does: by
      default, unless `config :kiln_cms, KilnCMS.Repo, ssl:` sets
      `middlebox_comp_mode: false`. So a server that accepts the hybrid but
      leaves the message out fails, and the row says that this is why. It also
      fails when the repo's own `versions` or `supported_groups` keep Kiln's
      connection off the hybrid. As with every probe, the certificate is not
      checked.
    * **SMTP relay**: `EHLO` and `STARTTLS` (or TLS at once, for a relay on
      implicit TLS), then the same TLS handshake. Like Kiln's own relay
      connection, it does not ask for the middlebox-compatibility message
      (#4053).
    * **Each enabled SFTP backup destination**: an SSH connection offering
      only the `mlkem768x25519-sha256` key exchange. OTP checks the host key
      after the key exchange, and the probe stops there by refusing every
      key (`KilnCMS.Backups.Destination.Sftp.Session.scan/3`), so it never
      logs in.

  No probe sends data or credentials. The TLS probes do not verify the
  server's certificate: they test the key exchange, which TLS 1.3 completes
  before the certificate arrives, and they close the connection right after.
  Kiln's real connections keep their own verification.

  A link Kiln is configured to open without encryption (`DATABASE_SSL=false`,
  `SMTP_TLS=false`) fails even when the server would accept the hybrid,
  because the data still crosses the network in the clear.

  When this node cannot offer the hybrid itself (a release built on an
  OpenSSL older than 3.5), every probe is skipped: a refused handshake would
  only prove what the first row already says.

  ## What it does not check

  S3-compatible storage, webhooks, single sign-on, AI providers and other
  HTTPS services Kiln calls. Their hosts are per-org settings or third-party
  APIs. Neither does it check a site's own SMTP relay (set per site), nor
  the mail Kiln delivers straight to each recipient's mail server
  (`MAIL_MODE=direct`): that STARTTLS is opportunistic and differs per
  recipient.
  """

  alias KilnCMS.Backups.Destination.Sftp.Session
  alias KilnCMS.Backups.Destination.Sftp.Target, as: SftpTarget
  alias KilnCMS.Crypto.Capabilities

  @timeout :timer.seconds(10)

  # What the site and SMTP probes add to the handshake. A server that leaves
  # out TLS 1.3's optional middlebox-compatibility message would otherwise end
  # the probe with an alert, and be reported as refusing the hybrid group it
  # accepts. Browsers don't wait for the message (#4075), and neither does
  # Kiln's own relay connection (`config/runtime/prod/mailer.exs`, #4053).
  # Kiln's Postgres connection does, so that probe follows the repo's setting.
  @no_middlebox [middlebox_comp_mode: false]

  # The repo's TLS options that decide whether its own handshake can use the
  # hybrid with a server that accepts it.
  @repo_tls [:middlebox_comp_mode, :versions, :supported_groups]

  defmodule Row do
    @moduledoc """
    One line of the report. `status` is `:pass`, `:fail`, `:unreachable`
    (the probe could not get far enough to say) or `:skipped` (nothing to
    test, or nothing a probe could prove). `fix` is set on every `:fail` and
    `:unreachable` row.
    """
    @enforce_keys [:check, :target, :status, :detail]
    defstruct [:check, :target, :status, :detail, :fix]

    @type status :: :pass | :fail | :unreachable | :skipped
    @type t :: %__MODULE__{
            check: String.t(),
            target: String.t(),
            status: status(),
            detail: String.t(),
            fix: String.t() | nil
          }
  end

  @typedoc """
  What to probe. `:plain` says Kiln itself connects without TLS, so the link
  fails whatever the server accepts. Postgres's `{:tls, options}` carries the
  repo's own `:middlebox_comp_mode`, `:versions` and `:supported_groups`,
  where it sets them.
  """
  @type target ::
          {:tls, String.t(), String.t(), :inet.port_number()}
          | {:postgres, String.t(), String.t(), :inet.port_number(), {:tls, keyword()} | :plain}
          | {:smtp, String.t(), String.t(), :inet.port_number(), :starttls | :implicit | :plain}
          | {:ssh, String.t(), SftpTarget.t()}
          | Row.t()

  @doc """
  Runs every probe and returns the rows, this node's first.

  Options:

    * `:targets`: what to probe (`targets/1` by default);
    * `:capabilities`: this node's report (`Capabilities.report/0`);
    * `:timeout`: the bound on each probe, 10 s by default;
    * anything `targets/1` takes.
  """
  @spec run(keyword()) :: [Row.t()]
  def run(opts \\ []) do
    caps = Keyword.get_lazy(opts, :capabilities, &Capabilities.report/0)
    targets = Keyword.get_lazy(opts, :targets, fn -> targets(opts) end)
    timeout = Keyword.get(opts, :timeout, @timeout)
    node = node_row(caps)

    rows =
      if node.status == :pass,
        do: probe_all(targets, timeout),
        else: Enum.map(targets, &not_probed/1)

    [node | rows]
  end

  @doc """
  The links this node's configuration names, in the order they are
  reported.

  Options, each read from the configuration when absent:

    * `:site`: `"host"` or `"host:port"` of the site, or `nil` to skip it;
    * `:repo_config`: the repo's configuration (`KilnCMS.Repo.config/0`);
    * `:mailer_config`: the mailer's (`config :kiln_cms, KilnCMS.Mailer`);
    * `:destinations`: a function returning `{:ok, destinations}` or
      `{:error, reason}`, called only here.
  """
  @spec targets(keyword()) :: [target()]
  def targets(opts \\ []) do
    destinations = Keyword.get(opts, :destinations, &enabled_destinations/0)

    [
      site(Keyword.get_lazy(opts, :site, &configured_site/0)),
      postgres(Keyword.get_lazy(opts, :repo_config, &KilnCMS.Repo.config/0)),
      smtp(
        Keyword.get_lazy(opts, :mailer_config, fn ->
          Application.get_env(:kiln_cms, KilnCMS.Mailer, [])
        end)
      )
      | sftp(destinations)
    ]
  end

  @doc "Whether no row failed or was unreachable."
  @spec passed?([Row.t()]) :: boolean()
  def passed?(rows), do: Enum.all?(rows, &(&1.status in [:pass, :skipped]))

  @doc """
  The rows as a table, then one fix per row that failed or was unreachable, as lines
  for `IO.puts/1` or `Mix.shell().info/1`.
  """
  @spec format([Row.t()], keyword()) :: [String.t()]
  def format(rows, opts \\ []) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    header = ["", "CHECK", "TARGET", "DETAIL"]
    cells = Enum.map(rows, &[label(&1.status), &1.check, &1.target, &1.detail])
    widths = widths([header | cells])

    fixes =
      rows
      |> Enum.filter(&(&1.status in [:fail, :unreachable] and is_binary(&1.fix)))
      |> Enum.map(&"  #{&1.check} (#{&1.target}): #{&1.fix}")

    [
      "Post-quantum key exchange check, #{DateTime.to_iso8601(DateTime.truncate(now, :second))}, " <>
        "node #{node()}",
      ""
    ] ++
      Enum.map([header | cells], &line(&1, widths)) ++
      if(fixes == [], do: [], else: ["", "To fix:" | fixes]) ++
      ["", verdict(rows)]
  end

  ## The node

  defp node_row(caps) do
    if Capabilities.post_quantum_key_exchange?(caps) do
      %Row{
        check: "This node",
        target: caps.openssl || "OpenSSL version unknown",
        status: :pass,
        detail: "offers #{Capabilities.hybrid_tls_group()} and #{Capabilities.hybrid_ssh_kex()}"
      }
    else
      %Row{
        check: "This node",
        target: caps.openssl || "OpenSSL version unknown",
        status: :fail,
        detail: Capabilities.summary(caps),
        fix:
          "OTP's crypto was built against an OpenSSL older than 3.5, so this node can't offer " <>
            "ML-KEM. Run the official image (built on Debian trixie since #3817) or rebuild " <>
            "OTP against OpenSSL 3.5 or later."
      }
    end
  end

  defp not_probed(%Row{} = row), do: row

  defp not_probed(target) do
    %Row{
      check: check(target),
      target: where(target),
      status: :skipped,
      detail: "not probed: this node can't offer the hybrid",
      fix: "Fix this node first (the first row), then run the check again."
    }
  end

  ## Targets

  defp configured_site do
    url = Application.get_env(:kiln_cms, KilnCMSWeb.Endpoint, [])[:url] || []
    if url[:scheme] == "https", do: url[:host]
  end

  defp site(nil) do
    %Row{
      check: "Site (inbound)",
      target: "-",
      status: :skipped,
      detail: "the site's URL is not https; name the public host with --site to test it"
    }
  end

  defp site(host_port) do
    {host, port} = split_host_port(host_port, 443)
    {:tls, "Site (inbound)", host, port}
  end

  defp postgres(config), do: postgres(config, config[:socket] || config[:socket_dir])

  defp postgres(config, nil) do
    mode =
      case config[:ssl] do
        off when off in [nil, false] -> :plain
        options when is_list(options) -> {:tls, Keyword.take(options, @repo_tls)}
        true -> {:tls, []}
      end

    {:postgres, "Postgres", to_string(config[:hostname] || "localhost"), config[:port] || 5432,
     mode}
  end

  defp postgres(_config, socket) do
    %Row{
      check: "Postgres",
      target: to_string(socket),
      status: :skipped,
      detail: "connects over a Unix socket; nothing crosses a network"
    }
  end

  defp smtp(config) do
    case config[:adapter] do
      Swoosh.Adapters.SMTP ->
        mode =
          cond do
            config[:ssl] == true -> :implicit
            config[:tls] == :never -> :plain
            true -> :starttls
          end

        {:smtp, "SMTP relay", to_string(config[:relay]),
         config[:port] || if(mode == :implicit, do: 465, else: 25), mode}

      KilnCMS.Mailer.DirectMX ->
        %Row{
          check: "SMTP relay",
          target: "direct to each recipient",
          status: :skipped,
          detail: "MAIL_MODE=direct: each recipient's server decides"
        }

      adapter ->
        %Row{
          check: "SMTP relay",
          target: inspect(adapter),
          status: :skipped,
          detail: "the mailer is not SMTP; not covered"
        }
    end
  end

  defp sftp(destinations) do
    case read(destinations) do
      {:ok, destinations} ->
        Enum.flat_map(destinations, &sftp_target/1)

      :error ->
        [
          %Row{
            check: "SFTP backups",
            target: "-",
            status: :unreachable,
            detail: "couldn't read the backup destinations",
            fix:
              "Check that this node reaches Postgres and its migrations have run " <>
                "(bin/migrate), then run the check again."
          }
        ]
    end
  end

  defp read(destinations) do
    case destinations.() do
      {:ok, rows} -> {:ok, rows}
      {:error, _error} -> :error
    end
  end

  defp sftp_target(%{kind: "sftp"} = destination) do
    check = "SFTP backup " <> inspect(destination.name)

    case SftpTarget.parse(destination.settings || %{}) do
      {:ok, target} ->
        [{:ssh, check, target}]

      {:error, message} ->
        [
          %Row{
            check: check,
            target: "-",
            status: :unreachable,
            detail: message,
            fix: "Correct the destination's settings under Backups, then run the check again."
          }
        ]
    end
  end

  defp sftp_target(_other_kind), do: []

  defp enabled_destinations do
    # As `KilnCMS.Backups.Destination.configured/0` reads them: a lost grant
    # is an error, not "no destinations".
    KilnCMS.Backups.list_enabled_backup_destinations(
      actor: KilnCMS.Backups.system(),
      authorize_with: :error
    )
  end

  ## Probing

  defp probe_all(targets, timeout) do
    targets
    |> Task.async_stream(&probe(&1, timeout),
      timeout: timeout + :timer.seconds(5),
      on_timeout: :kill_task,
      ordered: true,
      max_concurrency: 8
    )
    |> Enum.zip(targets)
    |> Enum.map(fn
      {{:ok, row}, _target} ->
        row

      {{:exit, _reason}, target} ->
        row(target, :unreachable, "the probe timed out")
    end)
  end

  @doc false
  # One probe, public for the tests.
  @spec probe(target(), timeout()) :: Row.t()
  def probe(%Row{} = row, _timeout), do: row

  def probe({:tls, _check, host, port} = target, timeout) do
    with_tcp(target, host, port, timeout, fn socket ->
      tls(target, socket, host, timeout, @no_middlebox)
    end)
  end

  def probe({:postgres, _check, host, port, mode} = target, timeout) do
    with_tcp(target, host, port, timeout, fn socket ->
      # SSLRequest: length 8, code 80877103.
      with :ok <- :gen_tcp.send(socket, <<8::32, 1234::16, 5679::16>>),
           {:ok, "S"} <- :gen_tcp.recv(socket, 1, timeout) do
        target
        |> tls(socket, host, timeout, repo_middlebox(mode))
        |> repo_own_limit(mode)
        |> plain(mode, "DATABASE_SSL=false")
      else
        {:ok, "N"} ->
          row(target, :fail, "the server does not offer TLS at all",
            fix:
              "Turn on ssl in postgresql.conf with OpenSSL 3.5 or later " <>
                "(and X25519MLKEM768 in ssl_groups on Postgres 18), then set DATABASE_SSL=true."
          )

        {:ok, _other} ->
          row(target, :unreachable, "unexpected answer to the TLS request (is this Postgres?)")

        {:error, reason} ->
          row(target, :unreachable, "no answer to the TLS request (#{inspect(reason)})")
      end
    end)
  end

  def probe({:smtp, _check, host, port, mode} = target, timeout) do
    with_tcp(target, host, port, timeout, fn socket ->
      result =
        if mode == :implicit,
          do: tls(target, socket, host, timeout, @no_middlebox),
          else: starttls(target, socket, host, timeout)

      plain(result, mode, "SMTP_TLS=false")
    end)
  end

  def probe({:ssh, _check, %SftpTarget{} = sftp} = target, timeout) do
    case Session.scan(sftp, nil, timeout: timeout, kex: [Capabilities.hybrid_ssh_kex()]) do
      {:ok, _offered} ->
        row(target, :pass, "accepts #{Capabilities.hybrid_ssh_kex()}")

      # Past the key exchange, so it accepted the hybrid.
      {:error, {:permanent, "the server accepted a login with no credentials"}} ->
        row(target, :pass, "accepts #{Capabilities.hybrid_ssh_kex()}")

      # OTP reports a key exchange that shares no algorithm only as "Key
      # exchange failed", which `Errors` words this way for a scan.
      {:error, {:permanent, "the server offers no host key or algorithm" <> _}} ->
        row(target, :fail, "refuses #{Capabilities.hybrid_ssh_kex()}",
          fix:
            "Upgrade the SFTP server: OpenSSH 9.9 and later accept mlkem768x25519-sha256 " <>
              "(10.0 prefers it)."
        )

      {:error, {:permanent, message}} ->
        row(target, :unreachable, message)

      {:error, message} when is_binary(message) ->
        row(target, :unreachable, message)

      {:error, other} ->
        row(target, :unreachable, inspect(other))
    end
  end

  defp with_tcp(target, host, port, timeout, fun) do
    case tcp_connect(host, port, timeout) do
      {:ok, socket} ->
        try do
          fun.(socket)
        after
          :gen_tcp.close(socket)
        end

      {:error, reason} ->
        row(target, :unreachable, "couldn't connect (#{:inet.format_error(reason)})")
    end
  end

  # An IP literal as given; a name over IPv4, then IPv6 when it has no IPv4
  # address (an AAAA-only database host, as `ECTO_IPV6=true` deployments use).
  defp tcp_connect(host, port, timeout) do
    options = [:binary, active: false]
    name = String.to_charlist(host)

    case :inet.parse_address(name) do
      {:ok, address} ->
        :gen_tcp.connect(address, port, options, timeout)

      {:error, _not_an_address} ->
        case :gen_tcp.connect(name, port, [:inet | options], timeout) do
          {:error, reason} when reason in [:nxdomain, :ehostunreach, :enetunreach] ->
            :gen_tcp.connect(name, port, [:inet6 | options], timeout)

          result ->
            result
        end
    end
  end

  # Verification is off on purpose: see the moduledoc. Only the hybrid group
  # is offered, so a finished handshake used it.
  #
  # `extra` says whether to wait for the middlebox-compatibility message:
  # `@no_middlebox`, or the repo's own setting for Postgres.
  defp tls(target, socket, host, timeout, extra) do
    options =
      [
        versions: [:"tlsv1.3"],
        supported_groups: [Capabilities.hybrid_tls_group()],
        verify: :verify_none,
        server_name_indication: sni(host)
      ] ++ extra

    case :ssl.connect(socket, options, timeout) do
      {:ok, tls} ->
        _ = :ssl.close(tls)
        row(target, :pass, "accepts #{Capabilities.hybrid_tls_group()}")

      {:error, {:tls_alert, {alert, description}}} ->
        if alert == :unexpected_message and to_string(description) =~ "middlebox_assert",
          do: no_middlebox_message(target),
          else: refused(target, "refuses #{Capabilities.hybrid_tls_group()} (TLS alert #{alert})")

      {:error, :closed} ->
        refused(
          target,
          "closed the connection during the handshake (likely refusing " <>
            "#{Capabilities.hybrid_tls_group()})"
        )

      {:error, reason} ->
        row(target, :unreachable, "the TLS handshake did not finish (#{inspect(reason)})")
    end
  end

  # OTP names the state it was in, `hello_middlebox_assert`, in the alert's
  # description. It gets there only after the server's hello has chosen the one
  # group offered, so the server does accept the hybrid. Only the Postgres
  # probe can end here: the others don't wait for the message.
  defp no_middlebox_message(target) do
    row(
      target,
      :fail,
      "accepts #{Capabilities.hybrid_tls_group()}, but leaves out TLS 1.3's optional " <>
        "middlebox-compatibility message, which Kiln's Postgres connection waits for",
      fix:
        "Set config :kiln_cms, KilnCMS.Repo, ssl: [middlebox_comp_mode: false] for " <>
          "production in config/project.exs, then rebuild. It loosens no security setting."
    )
  end

  # Waiting for the message only makes sense where Kiln's connection does.
  # Where that has no TLS, or can't use the hybrid at all, the row should name
  # that cause alone.
  defp repo_middlebox(:plain), do: @no_middlebox

  defp repo_middlebox({:tls, options}) do
    if repo_limit(options),
      do: @no_middlebox,
      else: Keyword.take(options, [:middlebox_comp_mode])
  end

  # The repo's own options keep its connection off the hybrid: the link fails
  # whatever the server accepts.
  defp repo_own_limit(%Row{status: status} = row, {:tls, options})
       when status in [:pass, :fail] do
    case repo_limit(options) do
      nil ->
        row

      {limit, fix} ->
        %{
          row
          | status: :fail,
            detail: row.detail <> "; Kiln's Postgres connection leaves out #{limit}",
            fix: join_fixes([row.fix, fix])
        }
    end
  end

  defp repo_own_limit(row, _mode), do: row

  # Erlang also refuses `versions` without TLS 1.3 next to
  # `middlebox_comp_mode`, so such a repo may not connect at all.
  defp repo_limit(options) do
    cond do
      leaves_out?(options, :versions, :"tlsv1.3") ->
        {"TLS 1.3 (versions)",
         "Remove versions from KilnCMS.Repo's ssl options, or add :\"tlsv1.3\" to it."}

      leaves_out?(options, :supported_groups, Capabilities.hybrid_tls_group()) ->
        {"#{Capabilities.hybrid_tls_group()} (supported_groups)",
         "Remove supported_groups from KilnCMS.Repo's ssl options, or add " <>
           ":#{Capabilities.hybrid_tls_group()} to it."}

      true ->
        nil
    end
  end

  defp leaves_out?(options, key, value) do
    case Keyword.fetch(options, key) do
      {:ok, values} -> value not in List.wrap(values)
      :error -> false
    end
  end

  defp join_fixes(fixes), do: fixes |> Enum.reject(&is_nil/1) |> Enum.join(" ")

  defp starttls(target, socket, host, timeout) do
    :ok = :inet.setopts(socket, packet: :line)

    with {:ok, 220, _greeting} <- reply(socket, timeout),
         :ok <- :gen_tcp.send(socket, "EHLO kiln-crypto-check\r\n"),
         {:ok, 250, extensions} <- reply(socket, timeout),
         :ok <- offers_starttls(extensions),
         :ok <- :gen_tcp.send(socket, "STARTTLS\r\n"),
         {:ok, 220, _ready} <- reply(socket, timeout) do
      :ok = :inet.setopts(socket, packet: :raw)
      tls(target, socket, host, timeout, @no_middlebox)
    else
      :no_starttls ->
        row(target, :fail, "the relay does not offer STARTTLS",
          fix: "Use a relay that offers STARTTLS, or its implicit-TLS port."
        )

      # The code only: no text the server sent is repeated.
      {:ok, code, _lines} ->
        row(target, :unreachable, "unexpected SMTP reply #{code}")

      {:error, reason} ->
        row(target, :unreachable, "the SMTP conversation stopped (#{inspect(reason)})")
    end
  end

  defp offers_starttls(extensions) do
    if Enum.any?(extensions, &(&1 |> String.trim() |> String.upcase() == "STARTTLS")),
      do: :ok,
      else: :no_starttls
  end

  # A reply's lines: "250-..." continue it, "250 ..." (or a bare "250") ends it.
  defp reply(socket, timeout, lines \\ []) do
    with {:ok, line} <- :gen_tcp.recv(socket, 0, timeout) do
      case reply_line(line) do
        {:more, text} -> reply(socket, timeout, [text | lines])
        {:last, code, text} -> {:ok, code, Enum.reverse([text | lines])}
        :malformed -> {:error, :malformed_reply}
      end
    end
  end

  defp reply_line(line) do
    {code, rest} = String.split_at(String.trim_trailing(line), 3)

    case {Integer.parse(code), rest} do
      {{code, ""}, "-" <> text} when code in 100..599 -> {:more, text}
      {{code, ""}, " " <> text} when code in 100..599 -> {:last, code, text}
      {{code, ""}, ""} when code in 100..599 -> {:last, code, ""}
      _malformed -> :malformed
    end
  end

  # Kiln itself connects in the clear: the link fails whatever the server
  # accepts.
  defp plain(%Row{status: status} = row, :plain, setting) when status in [:pass, :fail] do
    accepts = if status == :pass, do: "it accepts the hybrid, but ", else: ""

    %{
      row
      | status: :fail,
        detail: row.detail <> "; " <> accepts <> "Kiln connects without TLS (#{setting})",
        fix: join_fixes([row.fix, "Remove #{setting} so Kiln uses TLS."])
    }
  end

  defp plain(row, _mode, _setting), do: row

  defp refused({:tls, _, _, _} = target, detail),
    do:
      row(target, :fail, detail,
        fix:
          "Turn on X25519MLKEM768 where TLS ends in front of Kiln (load balancer, CDN or " <>
            "reverse proxy). It needs OpenSSL 3.5 or later; many CDNs offer it already."
      )

  defp refused({:postgres, _, _, _, _} = target, detail),
    do:
      row(target, :fail, detail,
        fix:
          "Run Postgres against OpenSSL 3.5 or later. On Postgres 18, include " <>
            "X25519MLKEM768 in ssl_groups."
      )

  defp refused({:smtp, _, _, _, _} = target, detail),
    do:
      row(target, :fail, detail,
        fix: "Ask the mail provider for X25519MLKEM768, or move to a relay that accepts it."
      )

  defp row(target, status, detail, opts \\ []) do
    fix =
      Keyword.get_lazy(opts, :fix, fn ->
        if status == :unreachable,
          do: "Check that this node can reach #{where(target)}, then run the check again."
      end)

    %Row{check: check(target), target: where(target), status: status, detail: detail, fix: fix}
  end

  defp check({_kind, check, _host, _port}), do: check
  defp check({_kind, check, _host, _port, _mode}), do: check
  defp check({:ssh, check, _target}), do: check

  defp where({_kind, _check, host, port}), do: host_port(host, port)
  defp where({_kind, _check, host, port, _mode}), do: host_port(host, port)
  defp where({:ssh, _check, %SftpTarget{host: host, port: port}}), do: host_port(host, port)

  defp host_port(host, port) do
    if String.contains?(host, ":"), do: "[#{host}]:#{port}", else: "#{host}:#{port}"
  end

  defp sni(host) do
    case :inet.parse_address(String.to_charlist(host)) do
      {:ok, _ip} -> :disable
      {:error, _not_ip} -> String.to_charlist(host)
    end
  end

  # "[::1]:443" or "[::1]": an IPv6 literal, its port after the bracket.
  defp split_host_port("[" <> bracketed = value, default) do
    case String.split(bracketed, "]", parts: 2) do
      [host, ""] -> {host, default}
      [host, ":" <> port] -> {host, port(port) || default}
      _malformed -> {value, default}
    end
  end

  defp split_host_port(value, default) do
    case String.split(value, ":") do
      [host, port] ->
        if port = port(port), do: {host, port}, else: {value, default}

      _host_or_ipv6 ->
        {value, default}
    end
  end

  defp port(text) do
    case Integer.parse(text) do
      {port, ""} when port in 1..65_535 -> port
      _not_a_port -> nil
    end
  end

  ## Formatting

  defp label(:pass), do: "PASS"
  defp label(:fail), do: "FAIL"
  defp label(:unreachable), do: "UNREACHABLE"
  defp label(:skipped), do: "SKIPPED"

  defp widths(rows) do
    rows
    |> Enum.zip_with(& &1)
    |> Enum.map(fn column -> column |> Enum.map(&String.length/1) |> Enum.max() end)
  end

  defp line(cells, widths) do
    {last, firsts} = List.pop_at(cells, -1)

    firsts
    |> Enum.zip(widths)
    |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
    |> Kernel.<>("  " <> last)
    |> String.trim_trailing()
  end

  defp verdict(rows) do
    counts = Enum.frequencies_by(rows, & &1.status)

    summary =
      [:pass, :fail, :unreachable, :skipped]
      |> Enum.filter(&Map.has_key?(counts, &1))
      |> Enum.map_join(", ", &"#{counts[&1]} #{String.downcase(label(&1))}")

    if passed?(rows),
      do: "Every link tested accepts hybrid post-quantum key exchange (#{summary}).",
      else: "Not every link accepts hybrid post-quantum key exchange (#{summary})."
  end
end
