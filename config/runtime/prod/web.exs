import Config

alias KilnCMS.Config.Env

# A fragment of config/runtime.exs, evaluated by it inside its
# `config_env() == :prod` guard — nothing here applies in dev or test. It sits
# at the position this block always occupied; evaluation ORDER matters, see the
# header of config/runtime.exs before moving anything.

# The secret key base is used to sign/encrypt cookies and other secrets.
# A default value is used in config/dev.exs and config/test.exs but you
# want to use a different value for prod and you most likely don't want
# to check this value into version control, so we use an environment
# variable instead.
secret_key_base =
  System.get_env("SECRET_KEY_BASE") ||
    raise """
    environment variable SECRET_KEY_BASE is missing.
    You can generate one by calling: mix phx.gen.secret
    """

# PHX_HOST is meant to be a bare host (e.g. "cms.example.com"), but is
# easy to misconfigure as a full URL. Strip any scheme/trailing slash so a
# `https://host` value doesn't get baked into the Endpoint's `url: [host:
# ...]` — Phoenix uses that host as-is (not re-parsed) both for generating
# absolute URLs and for validating the LiveView/channel socket's Origin
# header (check_origin), so a raw scheme prefix silently breaks both.
#
# Shared with `runtime/prod/mailer.exs` (the SMTP HELO name falls back to it),
# and a local variable does not cross a fragment boundary — hence a
# module rather than the same four lines in two files. See KilnCMS.Config.Host.
host = KilnCMS.Config.Host.canonical()

# CHECK_ORIGINS: comma-separated allowlist of extra origins permitted to
# open LiveView/channel sockets, for when the app is reachable on more than
# one hostname (e.g. mid domain migration). Entries may be full origins
# ("https://cms.example.com"), scheme-less ("//cms.example.com" — any
# scheme/port), or bare hosts (normalized to "//host"). The PHX_HOST origin
# is always kept, so this can only widen the allowlist. Unset ⇒ Phoenix's
# default: sockets are only accepted from the PHX_HOST origin.
extra_origins =
  "CHECK_ORIGINS"
  |> System.get_env("")
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))
  |> Enum.map(fn origin ->
    origin = String.trim_trailing(origin, "/")

    if String.starts_with?(origin, ["https://", "http://", "//"]) do
      origin
    else
      "//" <> origin
    end
  end)

# Accept sockets from the canonical host AND any of its subdomains — multi-tenant
# sites are served at `<org>.<host>` (epic #336), so a per-org LiveView/channel
# would otherwise fail the Origin check. `//*.host` matches any scheme/port. The
# explicit list (not `true`) is required for the wildcard; `CHECK_ORIGINS` still
# widens it (e.g. a custom domain mid-migration).
#
# The wildcard covers every subdomain of the base host, registered as an org or
# not, so passing it says nothing about WHICH org a socket may act as. That is
# each socket's own tenant resolution (#654) — every one of the four resolves
# from the host it connected on, whatever origin admitted it.
#
# KILN_CONSOLE_HOST (#740) and every org's console host under it
# (`<slug>.<console host>`, #1688) are Kiln's own hosts and serve the console's
# sockets, so they are admitted here rather than left for the operator to add
# to CHECK_ORIGINS. Under PHX_HOST (the layout passkeys need) the wildcard
# above already covered them; this is for a console host outside it.
console_origins =
  case "KILN_CONSOLE_HOST" |> System.get_env("") |> String.trim() |> String.downcase() do
    "" -> []
    console_host -> ["//" <> console_host, "//*." <> console_host]
  end

check_origin = ["https://" <> host, "//*." <> host] ++ console_origins ++ extra_origins

config :kiln_cms, :dns_cluster_query, System.get_env("DNS_CLUSTER_QUERY")

# Trusted reverse-proxy CIDRs. When set (comma-separated, e.g.
# "192.0.2.10,172.18.0.0/16"), KilnCMSWeb.Plugs.ClientIp rewrites remote_ip from
# the header TRUSTED_PROXY_HEADER names (below) so rate limiting keys on the real
# client. Only listed addresses are proxies, private ranges included (ADR 0123).
# When clients connect to the app directly, set it to `none` (any case, the whole
# value): stored as `["none"]`, no header is believed, and a forwarded request
# counts as the address that connected. Unset believes no header either, but
# can't tell such a client from a proxy nobody declared.
# Entries are trimmed, matching CHECK_ORIGINS above: `split(trim: true)` drops
# empty segments but not whitespace, so `192.0.2.10, 172.18.0.0/16` (a space
# after the comma) or a trailing newline from a mounted secret file is read as
# meant. A value with no entry in it (",") is kept as it is, so it reads as a
# list that does not parse (ADR 0123), not as unset; blank is unset, because
# compose files pass an empty string for a variable nobody set. `none` with
# anything beside it (`none,10.0.0.0/8`, `none,`) contradicts itself and does not
# parse either.
trusted_proxies = "TRUSTED_PROXIES" |> System.get_env("") |> String.trim()

trusted_proxy_entries =
  trusted_proxies
  |> String.split(",", trim: true)
  |> Enum.map(&String.trim/1)
  |> Enum.reject(&(&1 == ""))

config :kiln_cms,
       :trusted_proxies,
       (cond do
          String.downcase(trusted_proxies) == "none" ->
            ["none"]

          # `,` and `none,`: kept raw, so they read as a list that does not parse,
          # not as unset or as the `["none"]` above.
          trusted_proxies != "" and
              Enum.map(trusted_proxy_entries, &String.downcase/1) in [[], ["none"]] ->
            [trusted_proxies]

          true ->
            trusted_proxy_entries
        end)

# The one header those proxies are believed on: x-forwarded-for (the default),
# x-real-ip, x-client-ip or forwarded. Any other value believes none and is
# logged. See `KilnCMSWeb.Plugs.ClientIp.proxy_header_setting/1`.
config :kiln_cms,
       :trusted_proxy_header,
       KilnCMSWeb.Plugs.ClientIp.proxy_header_setting(System.get_env())

# The base host multi-tenant subdomains are carved from (epic #336): a request
# to `<org>.<TENANT_BASE_HOST>` resolves to that org. Defaults to PHX_HOST — set
# it explicitly only if tenant subdomains live under a different apex than the
# canonical URL host.
config :kiln_cms, :tenant_base_host, System.get_env("TENANT_BASE_HOST") || host

# Reject requests whose Host matches no organization instead of serving them
# the default org (#563). Unset, this is AUTO (#1547): off while there is one
# organization — where the bare host / an IP / the load balancer's
# health-check Host all legitimately arrive unmatched — and on once a second
# exists. `true` or `false` overrides auto either way.
#
# `fetch/1`, not `flag/2`: this must only OVERRIDE config when the operator
# actually set the variable. `flag/2` writes unconditionally, so an unset
# variable would rewrite a project overlay's `config :kiln_cms,
# :tenant_strict_host, true` back to false — silently, in production, on the
# multi-org deployment most likely to have set it. See `KilnCMS.Config.Env`.
with {:ok, strict_host?} <- KilnCMS.Config.Env.fetch("TENANT_STRICT_HOST") do
  config :kiln_cms, :tenant_strict_host, strict_host?
end

# API documentation surface — the OpenAPI document and the Swagger explorer
# (#567). Off in a production build; an operator publishing a public API
# turns it back on here. `fetch/1` rather than `flag/2` for the reason above:
# an unset variable must not rewrite a project overlay's own setting.
with {:ok, api_docs?} <- Env.fetch("API_DOCS_ENABLED") do
  config :kiln_cms, :api_docs, api_docs?
end

# GraphQL schema introspection — off in a production build (config/prod.exs),
# for the reason the API docs are. An operator publishing a public GraphQL API
# turns it back on here. Without it, a caller with an API key can still fetch
# the schema as SDL from `GET /api/graphql/schema.graphql`. `fetch/1`, as above.
with {:ok, introspection?} <- Env.fetch("GRAPHQL_INTROSPECTION_ENABLED") do
  config :kiln_cms, :graphql_introspection, introspection?
end

# White-label branding (#48, see `KilnCMS.Branding`) — the instance-wide layer
# beneath each site's own editor-managed row. Unset vars fall through to the
# stock KilnCMS defaults. Off-origin BRAND_LOGO_URL hosts must also be in
# CSP_IMG_SRC or the browser will block the image.
#
# BRAND_PRIMARY_COLOR must be a hex colour (`#1d4ed8` or `#1d4`), and is
# checked HERE rather than only where it is used (#1089). `KilnCMS.Branding`
# still rejects a bad value — it is the same grammar wherever the colour comes
# from, and the editor-managed row goes through it too — but its rejection is
# a bare `Logger.warning`, which `Sentry.LoggerHandler`'s defaults
# (`level: :error`, `capture_log_messages: false`) drop. So on the env path
# that was container stdout and nowhere else, for a value that changes what
# every page looks like. Reading it through the collector puts it in the same
# boot-warning replay as every other misconfiguration in this file (#634).
brand_primary_color_raw = System.get_env("BRAND_PRIMARY_COLOR", "")

brand_primary_color =
  case KilnCMS.CMS.Validations.BrandTokens.normalize_color(brand_primary_color_raw) do
    nil ->
      # Blank — including whitespace-only — is "leave this alone", the same
      # rule a bare `FOO=` gets everywhere else in this file; warning about it
      # would be noise on every boot. `normalize_color/1` trims for itself, so
      # only the emptiness test needs to.
      #
      # The RAW value goes to the collector, untrimmed: the trimming is a
      # candidate explanation for the mismatch, so echoing the normalized form
      # hands the operator the one spelling that is not in their compose file.
      unless String.trim(brand_primary_color_raw) == "" do
        Env.record_unusable(
          "BRAND_PRIMARY_COLOR",
          brand_primary_color_raw,
          "a hex colour such as #1d4ed8 or #1d4"
        )
      end

      nil

    # Normalized (downcased, shorthand expanded) rather than raw: `Branding`
    # would do it on every read anyway, and writing the canonical form means
    # the value the tokens are built from is the one an operator sees.
    normalized ->
      normalized
  end

branding_config = []

branding_config =
  if site_name = System.get_env("SITE_NAME") do
    Keyword.put(branding_config, :site_name, site_name)
  else
    branding_config
  end

branding_config =
  if logo_url = System.get_env("BRAND_LOGO_URL") do
    Keyword.put(branding_config, :logo_url, logo_url)
  else
    branding_config
  end

branding_config =
  if favicon_url = System.get_env("BRAND_FAVICON_URL") do
    Keyword.put(branding_config, :favicon_url, favicon_url)
  else
    branding_config
  end

branding_config =
  if brand_primary_color do
    Keyword.put(branding_config, :primary_color, brand_primary_color)
  else
    branding_config
  end

if branding_config != [] do
  config :kiln_cms, :branding, branding_config
end

# The public base URL every absolute public link is built from — sitemap,
# feeds, canonical tags, newsletter emails, preview links (#1833). Until this
# line nothing set it in a release, which kept config.exs's
# `http://localhost:4000`. Derived from the same host as the endpoint `url:`
# below (`https://<PHX_HOST>`) unless PUBLIC_BASE_URL says otherwise; an
# unusable value raises at boot. See KilnCMS.Config.PublicBaseUrl.
config :kiln_cms, :public_base_url, KilnCMS.Config.PublicBaseUrl.from_env()

config :kiln_cms, KilnCMSWeb.Endpoint,
  url: [host: host, port: 443, scheme: "https"],
  check_origin: check_origin,
  http: [
    # Enable IPv6 and bind on all interfaces.
    # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
    # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
    # for details about using IPv6 vs IPv4 and loopback vs public addresses.
    ip: {0, 0, 0, 0, 0, 0, 0, 0}
  ],
  secret_key_base: secret_key_base

# The read half of a `SECRET_KEY_BASE` rotation (#1487): set this to the OLD
# value, next to the new `SECRET_KEY_BASE`, and `KilnCMS.Keys.Vault` still opens
# what was stored under it while every write uses the new one. Run the
# re-encryption task, then unset it. Vault only — sessions and tokens are still
# a hard cutover. Read raw rather than through `KilnCMS.Config.Env`, which is
# for flags and counts and echoes what it reads. Kept byte-for-byte, as
# `SECRET_KEY_BASE` is: the Vault drops a blank entry, or a copy of the current
# secret, itself.
config :kiln_cms, KilnCMS.Keys.Vault,
  previous_secret_key_bases: List.wrap(System.get_env("PREVIOUS_SECRET_KEY_BASE"))

# Signs keyset pagination cursors (#3272), so Ash decodes only cursors this
# deployment issued: a forged one is refused before it is decoded
# (EEF-CVE-2026-124283). Derived from SECRET_KEY_BASE, as Ash's installer does,
# so Ash never signs with the key Phoenix is given and every node that shares
# SECRET_KEY_BASE accepts the others' cursors. Rotating SECRET_KEY_BASE
# invalidates cursors in flight: a client restarts its pagination.
config :ash,
  keyset_signing_secret: :crypto.mac(:hmac, :sha256, secret_key_base, "ash keyset signing")

config :kiln_cms,
  token_signing_secret:
    System.get_env("TOKEN_SIGNING_SECRET") ||
      raise("Missing environment variable `TOKEN_SIGNING_SECRET`!")

# A one-click platform's own client-address header (#1548): `fly-client-ip`,
# `x-real-ip` (Railway) or `do-connecting-ip`. Honoured only when the variables
# that platform's runtime sets are present too; otherwise refused and logged.
# See `KilnCMSWeb.Plugs.ClientIp.header_setting/1`.
config :kiln_cms,
       :client_ip_header,
       KilnCMSWeb.Plugs.ClientIp.header_setting(System.get_env())
