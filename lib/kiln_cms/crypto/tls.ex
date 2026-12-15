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

  ## The default profile adds nothing

  Today there is one profile, `:pq_preferred`, and in it both functions return
  the options they were given. OTP's own defaults stay in charge: when built
  against OpenSSL 3.5 or later (`KilnCMS.Crypto.Capabilities`), they offer the
  hybrid `x25519mlkem768` and `mlkem768x25519-sha256` first and fall back to
  classical key exchange for a peer without them.

  The strict profile (#3822) decides which links it restricts to the hybrid.
  The plan names Postgres, backups, webhooks and mail, and never
  `:mail_direct` or `:third_party`. Site admins choose the servers behind
  `:mail_site`, `:storage_site`, `:backups` and `:webhooks`, so those are
  links of their own: #3822 can treat them apart from the operator's.

  Options merged after these, such as `:req_options` from config or a
  `DATABASE_URL` query like `?ssl=true`, still replace what this module
  returns. #3822 has to apply its profile after them.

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

  @typedoc "The crypto profile. Only `:pq_preferred` exists until #3822."
  @type profile :: :pq_preferred

  @doc "Every link, in the order of the moduledoc's table."
  @spec links() :: [link()]
  def links, do: @links

  @doc "The profile in force: `:pq_preferred`."
  @spec profile() :: profile()
  def profile, do: :pq_preferred

  @doc """
  The client TLS options for a connection on `link`: `base` (what the call
  site already sets, such as certificate verification) with the profile's
  options over it. In `:pq_preferred`, `base` unchanged.
  """
  @spec client_opts(link(), keyword()) :: keyword()
  def client_opts(link, base \\ []) when link in @links and is_list(base),
    do: Keyword.merge(base, tls_profile(profile(), link))

  @doc """
  The SSH client options for a connection on `link`: `base` with the
  profile's options over it. In `:pq_preferred`, `base` unchanged.

  `:preferred_algorithms` is merged one algorithm class at a time, so a
  profile that sets `kex` keeps the caller's `public_key` (the host key types
  it trusts).
  """
  @spec ssh_opts(link(), keyword()) :: keyword()
  def ssh_opts(link, base) when link in @links and is_list(base),
    do: merge_ssh(base, ssh_profile(profile(), link))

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

  defp tls_profile(:pq_preferred, _link), do: []

  defp ssh_profile(:pq_preferred, _link), do: []
end
