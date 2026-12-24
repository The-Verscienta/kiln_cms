defmodule KilnCMS.Crypto.TLS do
  @moduledoc """
  The one place that decides the TLS and SSH options of the connections Kiln
  opens (#3821, Phase 1.1 of `docs/plans/2026-12-11-post-quantum-cryptography.md`).

  Every call site that builds its own client TLS options passes them through
  `client_opts/2`, and the SFTP session passes its SSH options through
  `ssh_opts/2`, naming the *link* the connection serves:

  | Link | Connections |
  |---|---|
  | `:database` | Postgrex, under `DATABASE_SSL` |
  | `:mail` | The operator's SMTP relay (`SMTP_HOST`) |
  | `:mail_site` | A site's own SMTP relay, set in its mail settings |
  | `:mail_direct` | `MAIL_MODE=direct`: straight to each recipient's server |
  | `:storage` | The operator's media storage on S3 |
  | `:storage_site` | A site's own media store |
  | `:backups` | Backup destinations: S3, WebDAV, SFTP |
  | `:webhooks` | Webhook deliveries |
  | `:third_party` | Everything else through `KilnCMS.SafeFetch`: oEmbed, link checks, AI providers, single sign-on, social networks, push, CDN purges |

  ## Profiles

  `KILN_CRYPTO_PROFILE` picks one, read once at boot:

  - **`pq_preferred`** (the default) adds nothing. OTP's own defaults stay in
    charge: when built against OpenSSL 3.5 or later
    (`KilnCMS.Crypto.Capabilities`), they offer the hybrid `x25519mlkem768`
    and `mlkem768x25519-sha256` first and fall back to classical key exchange
    for a peer without them.
  - **`pq_required`** (#3822) refuses classical key exchange on the links
    in `strict_links/0`: `:database`, `:mail`, `:mail_site`, `:backups` and
    `:webhooks`. On them TLS is 1.3 only (TLS 1.2 has no hybrid) with the one
    group `x25519mlkem768`, and SSH offers only `mlkem768x25519-sha256`. A
    peer without the hybrid fails the handshake. `:mail_direct`, `:storage`,
    `:storage_site` and `:third_party` stay as in `pq_preferred`: their
    peers are recipients' mail servers, media stores and outside services,
    which Kiln can't expect to support it. Boot refuses `pq_required` on a
    runtime without the hybrids (`KilnCMS.Application`). It also changes two
    defaults that are no connection options: form notification mail leaves the
    submitted answers out (`KilnCMS.Forms.NotificationContents`, #3826), push
    notifications say nothing about what happened (`KilnCMS.Push.Payload`,
    #3825), and neither does workflow and task mail
    (`KilnCMS.Notifications.MailContents`).

  The profile is applied after every other source of options: a Req
  request's options are finished by `req_finalize/3` once config
  `:req_options` are merged, and `KilnCMS.Repo`'s `init/2` applies it to the
  `ssl:` a `DATABASE_URL` query (`?ssl=true`) would otherwise replace.

  ## What does not pass through here

  These keep OTP's defaults, or set their own:

  - Calls Kiln makes with Req directly: the update check, Stripe, the
    witness log, the operator's Meilisearch (`MEILI_URL`) and the OTLP
    exporter. Sentry uses its own client. A site's own Meilisearch goes
    through `KilnCMS.SafeFetch` as `:third_party`.
  - `KilnCMS.Crypto.Check`, whose probes offer only the hybrid on purpose.
  - `pg_dump` and `pg_restore` for backups: libpq negotiates TLS itself, from
    `PGSSLMODE`.
  - Plain HTTP and unencrypted SMTP or Postgres, which have no TLS to set.
    Under `pq_required`, webhooks and backups refuse a plain `http://` URL
    (`plaintext_refusal/2`); Postgres with `DATABASE_SSL=false` and a relay
    with `SMTP_TLS=false` only warn at boot, since a private network is a
    supported way to run them.
  """

  @links [
    :database,
    :mail,
    :mail_site,
    :mail_direct,
    :storage,
    :storage_site,
    :backups,
    :webhooks,
    :third_party
  ]

  @typedoc "What a connection is for. See the moduledoc."
  @type link ::
          :database
          | :mail
          | :mail_site
          | :mail_direct
          | :storage
          | :storage_site
          | :backups
          | :webhooks
          | :third_party

  @strict_links [:database, :mail, :mail_site, :backups, :webhooks]
  @profiles %{"pq_preferred" => :pq_preferred, "pq_required" => :pq_required}

  @strict_tls [versions: [:"tlsv1.3"], supported_groups: [:x25519mlkem768]]
  @strict_ssh [preferred_algorithms: [kex: [:"mlkem768x25519-sha256"]]]

  @typedoc "The crypto profile. See the moduledoc."
  @type profile :: :pq_preferred | :pq_required

  @doc "Every link, in the order of the moduledoc's table."
  @spec links() :: [link()]
  def links, do: @links

  @doc "The links `:pq_required` restricts to the hybrid."
  @spec strict_links() :: [link()]
  def strict_links, do: @strict_links

  @doc """
  The profile in force: `config :kiln_cms, KilnCMS.Crypto.TLS, profile:`,
  which `config/runtime/prod/crypto.exs` sets from `KILN_CRYPTO_PROFILE`.
  `:pq_preferred` when unset.
  """
  @spec profile() :: profile()
  def profile,
    do: Application.get_env(:kiln_cms, __MODULE__, []) |> Keyword.get(:profile, :pq_preferred)

  @doc """
  `KILN_CRYPTO_PROFILE` as a profile: unset or empty is `:pq_preferred`.
  Any other value raises, so a typo can't leave a node that was meant to be
  strict running classical. For `config/runtime/prod/*.exs`, which run
  before the app's config is set and so pass the profile explicitly.
  """
  @spec env_profile!(String.t() | nil) :: profile()
  def env_profile!(value \\ System.get_env("KILN_CRYPTO_PROFILE"))

  def env_profile!(value) when value in [nil, ""], do: :pq_preferred

  def env_profile!(value) when is_binary(value) do
    case Map.fetch(@profiles, value |> String.trim() |> String.downcase()) do
      {:ok, profile} ->
        profile

      :error ->
        raise ArgumentError,
              "KILN_CRYPTO_PROFILE=#{inspect(value)} is not a profile: use pq_preferred " <>
                "(the default) or pq_required. See docs/security-posture.md#post-quantum-key-exchange."
    end
  end

  @doc "Whether `profile` restricts `link` to the hybrid."
  @spec strict?(link(), profile()) :: boolean()
  def strict?(link, profile \\ profile()) when link in @links,
    do: profile == :pq_required and link in @strict_links

  @doc """
  The client TLS options for a connection on `link`: `base` (what the call
  site already sets, such as certificate verification) with the profile's
  options over it. In `:pq_preferred`, `base` unchanged.
  """
  @spec client_opts(link(), keyword(), profile()) :: keyword()
  def client_opts(link, base \\ [], profile \\ profile()) when link in @links and is_list(base),
    do: Keyword.merge(base, tls_profile(profile, link))

  @doc """
  The SSH client options for a connection on `link`: `base` with the
  profile's options over it. In `:pq_preferred`, `base` unchanged.

  `:preferred_algorithms` is merged one algorithm class at a time, so a
  profile that sets `kex` keeps the caller's `public_key` (the host key types
  it trusts).
  """
  @spec ssh_opts(link(), keyword(), profile()) :: keyword()
  def ssh_opts(link, base, profile \\ profile()) when link in @links and is_list(base),
    do: merge_ssh(base, ssh_profile(profile, link))

  @doc false
  # Public so the deep merge can be tested before any profile uses it.
  @spec merge_ssh(keyword(), keyword()) :: keyword()
  def merge_ssh(base, overrides) do
    Keyword.merge(base, overrides, fn
      :preferred_algorithms, ours, theirs -> Keyword.merge(ours, theirs)
      _key, _ours, theirs -> theirs
    end)
  end

  @doc """
  The `connect_options` additions for a Req request to `url` on `link`:
  `[transport_opts: ...]` for HTTPS when the profile sets something, and
  `[]` otherwise.

  For a call site with no TLS options of its own. Req moves a request with
  `:transport_opts` to a pool of its own, and Mint hands them to `:gen_tcp`
  over plain HTTP, where TLS options don't belong. So nothing is added when
  there is nothing to add, or when the URL isn't HTTPS.
  """
  @spec req_transport(link(), String.t()) :: keyword()
  def req_transport(link, url) when link in @links and is_binary(url) do
    case {URI.parse(url).scheme, client_opts(link, [])} do
      {"https", [_ | _] = options} -> [transport_opts: options]
      _plain_or_nothing -> []
    end
  end

  @doc """
  An Ecto repo's config with the profile applied to its TLS, for
  `KilnCMS.Repo`'s `init/2`. A `DATABASE_URL` `ssl=` query parameter is folded
  into `:ssl` and removed from `:url`, since Ecto would otherwise merge it
  over `:ssl` after `init/2`: `ssl=true` gets the profile's options, and
  `ssl=false` stays unencrypted (warned about at boot under `pq_required`).
  Unchanged when the profile adds nothing on `:database`.
  """
  @spec repo_config(keyword(), profile()) :: keyword()
  def repo_config(config, profile \\ profile()) when is_list(config) do
    if tls_profile(profile, :database) == [] do
      config
    else
      {url, url_ssl} = pop_url_ssl(Keyword.get(config, :url))

      # `ssl: true` is Postgrex's own shorthand for verifying against the
      # system CAs; a list gets no CAs from it. So `true` becomes that list.
      ssl =
        case {url_ssl, Keyword.get(config, :ssl, false)} do
          {false, _configured} -> false
          {true, configured} when is_list(configured) -> configured
          {true, _configured} -> [cacerts: :public_key.cacerts_get()]
          {nil, true} -> [cacerts: :public_key.cacerts_get()]
          {nil, configured} -> configured
        end

      config
      |> then(&if(url, do: Keyword.put(&1, :url, url), else: &1))
      |> Keyword.put(:ssl, if(is_list(ssl), do: client_opts(:database, ssl, profile), else: ssl))
    end
  end

  # The URL without its `ssl` query parameter, and that parameter as a
  # boolean (`nil` when absent), read as Ecto reads it.
  defp pop_url_ssl(url) when is_binary(url) do
    uri = URI.parse(url)
    query = if uri.query, do: URI.decode_query(uri.query), else: %{}

    case Map.pop(query, "ssl") do
      {nil, _query} ->
        {url, nil}

      {value, rest} when value in ["true", "false"] ->
        rest = if rest == %{}, do: nil, else: URI.encode_query(rest)
        {URI.to_string(%{uri | query: rest}), value == "true"}

      # Ecto reads only these two; anything else must not quietly turn into
      # an unencrypted connection.
      {_value, _rest} ->
        raise ArgumentError,
              "DATABASE_URL's ssl= must be true or false under KILN_CRYPTO_PROFILE=pq_required"
    end
  end

  defp pop_url_ssl(url), do: {url, nil}

  @doc """
  `options`, a Req request's finished options for `url` on `link`, with the
  profile's TLS options laid over `connect_options[:transport_opts]`. Called
  last, after config `:req_options`, so nothing merged later can undo the
  profile. Unchanged when the profile adds nothing, or for plain HTTP.
  """
  @spec req_finalize(link(), String.t() | URI.t(), keyword()) :: keyword()
  def req_finalize(link, url, options) when link in @links and is_list(options) do
    case {URI.parse(url).scheme, tls_profile(profile(), link)} do
      {"https", [_ | _] = profile_options} ->
        # Every `connect_options` entry, in order, as Req would see the last
        # one win: a caller's or config's own (a proxy, say) is kept.
        connect =
          options
          |> Keyword.get_values(:connect_options)
          |> Enum.reduce([], &merge_connect(&2, &1))

        transport = Keyword.merge(Keyword.get(connect, :transport_opts, []), profile_options)

        options
        |> Keyword.delete(:connect_options)
        |> Keyword.put(:connect_options, Keyword.put(connect, :transport_opts, transport))

      _plain_or_nothing ->
        options
    end
  end

  defp merge_connect(ours, theirs) do
    Keyword.merge(ours, theirs, fn
      :transport_opts, a, b -> Keyword.merge(a, b)
      _key, _a, b -> b
    end)
  end

  @doc """
  `nil`, or why `url` is refused on `link`: under `pq_required` a strict
  link sends nothing in the clear, so a plain `http://` webhook or backup
  URL is refused before anything is sent.
  """
  @spec plaintext_refusal(link(), String.t() | URI.t()) :: String.t() | nil
  def plaintext_refusal(link, url) when link in @links do
    if strict?(link) and URI.parse(url).scheme == "http",
      do:
        "KILN_CRYPTO_PROFILE=pq_required refuses plain http:// here; use an https:// URL " <>
          "whose server offers hybrid post-quantum key exchange"
  end

  @doc """
  What to add to an error on `link` when `pq_required` may be its cause: a
  failed TLS handshake (`reason` is anything whose `inspect/1` names a TLS
  alert or failure) or SSH key exchange. `""` otherwise, so callers can
  append it unconditionally.
  """
  @spec refusal_hint(link(), term()) :: String.t()
  def refusal_hint(link, reason) when link in @links do
    if strict?(link) and handshake_failure?(reason),
      do:
        " (KILN_CRYPTO_PROFILE=pq_required accepts only hybrid post-quantum key exchange " <>
          "(x25519mlkem768 over TLS 1.3, or mlkem768x25519-sha256 over SSH) on this link, " <>
          "and the server may not offer it. " <> how_to_check(link) <> ")",
      else: ""
  end

  # `KilnCMS.Crypto.Check` tests Postgres, the operator's relay and SFTP
  # backup destinations; the rest it can't reach on its own.
  defp how_to_check(link) when link in [:database, :mail, :backups],
    do:
      "Run `mix kiln.crypto.check` (on a release, `bin/kiln_cms eval " <>
        "'KilnCMS.Release.crypto_check()'`); it tests Postgres, the SMTP relay and SFTP " <>
        "destinations, not S3 or WebDAV ones"

  defp how_to_check(_link),
    do:
      "Ask the server's operator whether it offers X25519MLKEM768; `mix kiln.crypto.check` " <>
        "does not test this link"

  # The alerts a missing group or TLS version produces, gen_smtp's STARTTLS
  # failure (which keeps no detail), and OTP SSH's key exchange failure. A
  # certificate alert (expired, unknown CA) is not one of them.
  @refusal_alerts ~w(handshake_failure insufficient_security protocol_version illegal_parameter)

  defp handshake_failure?(reason) do
    text = if is_binary(reason), do: reason, else: inspect(reason)

    Enum.any?(@refusal_alerts, &(text =~ "{:#{&1},")) or text =~ ":tls_failed" or
      text =~ ~r/key exchange failed/i
  end

  defp tls_profile(:pq_required, link) when link in @strict_links, do: @strict_tls
  defp tls_profile(_profile, _link), do: []

  defp ssh_profile(:pq_required, link) when link in @strict_links, do: @strict_ssh
  defp ssh_profile(_profile, _link), do: []
end
