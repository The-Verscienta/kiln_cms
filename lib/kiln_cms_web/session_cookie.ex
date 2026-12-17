defmodule KilnCMSWeb.SessionCookie do
  @moduledoc """
  The session cookie's whole shape, and the one rule that governs the names of
  every cookie Kiln authenticates with.

  Kiln serves every organization as a sibling host under a single registrable
  domain (`<slug>.<base_host>`, epic #336). A cookie set without a `Domain`
  attribute is host-scoped for *reads*, but RFC 6265 places no such limit on
  *writes*: script running on any `*.<base_host>` origin can set a cookie for
  the parent domain, and the browser then sends it to every sibling. That is
  cross-tenant session fixation, and the origins that can run script are not
  hypothetical — a stored XSS on the attacker's own tenant, a dangling
  subdomain, or #490's per-org code injection, which puts an org admin's script
  there by design.

  Two cookies of one name reach the server in the same `Cookie` header, and
  which one is honoured is not the coin-flip it looks like. `Plug.Conn.Cookies`
  builds its map so that the **first** pair in the header wins, and RFC 6265
  §5.4 sends longer `Path`s first. So the attacker does not race the victim's
  session — they outrank it, with `Domain=.<base_host>; Path=/editor`, which
  sorts ahead of the victim's `Path=/` on exactly the authoring routes worth
  taking. Simply planting the cookie in a browser that has no session yet works
  too, and outlives sign-out, because nothing on the server ever deletes a
  cookie it did not set.

  The `__Host-` prefix closes all of that at the source rather than at the tie:
  the browser refuses to *store* a cookie of that name unless it is `Secure`,
  has `Path=/`, and carries **no** `Domain`, so the sibling origin's write is
  rejected before it is ever sent. That is exactly the shape below, so the
  prefix costs nothing — except that it cannot be used without `Secure`, and
  dev, test and e2e run over plain HTTP. Hence the rule: the prefix rides the
  same `:secure_session_cookie` flag as `Secure` itself, in one expression, so
  the two cannot drift apart and leave the browser silently discarding every
  session. (Some browsers do accept `Secure` on `http://localhost`; Safari and
  any non-localhost HTTP dev host do not, so the bare name is what the
  non-production envs can rely on.)

  ## The rule covers remember-me too (#699)

  A second cookie that signs a request in is a second cookie a sibling origin
  can plant, and the remember-me token is the *better* prize: thirty days rather
  than a browser session, and it needs no pre-existing session on the target
  host — `sign_in_with_remember_me` runs ahead of `load_from_session`, so
  planting one signs the victim in as the attacker on their next page load.

  So `remember_me_key/1` rides the same flag, and `KilnCMSWeb.AuthController`
  overrides AshAuthentication's cookie writer to pair it with the attributes the
  prefix requires — from `remember_me_options/1`, so the production shape is
  constructible from a non-production build the way `options/1` is. The
  library's default writer hardcodes `secure: Mix.env() != :dev` and leaves the
  name unprefixed, which is exactly the shape #686 closed for the session
  cookie.

  The name is an **atom** because `remember_me`'s DSL takes one, and it is read
  back on the *read* path from that same DSL value — so setting it here is what
  makes both ends agree. A prefixed name written by the controller but read
  under the bare name would fail open: the browser would send nothing, and every
  remembered user would silently stop being remembered.

  See #686, #699 and `docs/threat-model.md`.
  """

  @base "_kiln_cms_key"
  @host_prefix "__Host-"

  # Neither value is a secret on its own — both are combined with
  # `secret_key_base` via PBKDF2 (`Plug.Crypto.KeyGenerator`) to derive the
  # actual signing/encryption keys, and `secret_key_base` is what carries the
  # real entropy. But the literals below used to be the only possible value:
  # every KilnCMS deployment built from this open-source tree derived its
  # session keys from the same public salt, rather than something specific to
  # the deployment. `Application.compile_env/3` here is the same pattern
  # `:secure_session_cookie` already uses (see the moduledoc): a downstream
  # overlay's `config/project.exs` can set `config :kiln_cms,
  # :session_signing_salt, "…"` / `:session_encryption_salt` to something
  # deployment-specific, and the default preserves the exact value every
  # existing deployment already derives its keys from — changing it
  # invalidates every live session. `options/1` refuses anything but a
  # non-empty string; see `salt!/2` for why that cannot be left to Plug.
  @signing_salt Application.compile_env(:kiln_cms, :session_signing_salt, "Dsoh9oKb")
  @encryption_salt Application.compile_env(:kiln_cms, :session_encryption_salt, "8fso5iqxDfI")

  @doc """
  The session cookie name for a given `Secure` setting.

  `true` (production) yields the `__Host-`-prefixed name; `false` (dev, test,
  e2e — plain HTTP) yields the bare name.

      iex> KilnCMSWeb.SessionCookie.key(true)
      "__Host-_kiln_cms_key"

      iex> KilnCMSWeb.SessionCookie.key(false)
      "_kiln_cms_key"
  """
  @spec key(boolean()) :: String.t()
  def key(true), do: @host_prefix <> @base
  def key(false), do: @base

  @doc """
  The remember-me cookie name for a given `Secure` setting, as an atom.

  An atom because `remember_me`'s `cookie_name` DSL option takes one, and that
  DSL value is what the *read* path keys on — see the moduledoc.

      iex> KilnCMSWeb.SessionCookie.remember_me_key(true)
      :"__Host-remember_me"

      iex> KilnCMSWeb.SessionCookie.remember_me_key(false)
      :remember_me
  """
  @spec remember_me_key(boolean()) :: atom()
  def remember_me_key(true), do: :"__Host-remember_me"
  def remember_me_key(false), do: :remember_me
  def remember_me_key(other), do: raise_non_boolean(other)

  @doc """
  The `Plug.Conn.put_resp_cookie/4` options for the remember-me cookie.

  Here rather than inline in `KilnCMSWeb.AuthController` for the reason
  `options/1` is here: `:secure_session_cookie` is compile-time and only
  `config/prod.exs` sets it, so a test that reads what this build emits asserts
  the dev shape and passes whatever a release would ship. Constructible for
  `true` from a non-production build, this is assertable.

      iex> KilnCMSWeb.SessionCookie.remember_me_options(true)[:secure]
      true

      iex> KilnCMSWeb.SessionCookie.remember_me_options(true)[:path]
      "/"
  """
  @spec remember_me_options(boolean()) :: keyword()
  def remember_me_options(secure?) when is_boolean(secure?) do
    [
      http_only: true,
      same_site: "Lax",
      # The two the `__Host-` prefix depends on, alongside `Secure`. Pinned
      # rather than left to Plug's defaults so a later edit has to state the
      # intent to break them — a browser discards a `__Host-` cookie that
      # violates either, silently.
      secure: secure?,
      path: "/"
    ]
  end

  def remember_me_options(other), do: raise_non_boolean(other)

  @doc """
  The known-device cookie name for a given `Secure` setting
  (`KilnCMSWeb.KnownDeviceCookie`).

  It signs nobody in, but it does lift a check for the account it names, so a
  sibling origin must not be able to plant one: the same `__Host-` rule as
  the session and remember-me cookies.

      iex> KilnCMSWeb.SessionCookie.known_device_key(true)
      "__Host-kiln_known_device"

      iex> KilnCMSWeb.SessionCookie.known_device_key(false)
      "kiln_known_device"
  """
  @spec known_device_key(boolean()) :: String.t()
  def known_device_key(true), do: @host_prefix <> "kiln_known_device"
  def known_device_key(false), do: "kiln_known_device"
  def known_device_key(other), do: raise_non_boolean(other)

  @doc """
  The `Plug.Conn.put_resp_cookie/4` options for the known-device cookie,
  without its `max_age` (`KilnCMS.Accounts.KnownDevice.max_age/0`). The
  attributes the `__Host-` prefix needs, as for `remember_me_options/1`.

      iex> KilnCMSWeb.SessionCookie.known_device_options(true)[:secure]
      true

      iex> KilnCMSWeb.SessionCookie.known_device_options(true)[:path]
      "/"
  """
  @spec known_device_options(boolean()) :: keyword()
  def known_device_options(secure?) when is_boolean(secure?), do: remember_me_options(secure?)
  def known_device_options(other), do: raise_non_boolean(other)

  defp raise_non_boolean(value) do
    raise ArgumentError, """
    config :kiln_cms, :secure_session_cookie must be a boolean, got: #{inspect(value)}

    It sets both the auth cookies' `Secure` attribute and their `__Host-`
    prefix, which browsers only honour together. A non-boolean cannot be
    coerced safely: any non-empty string is truthy, so "false" would mark the
    cookies `Secure` under the unprefixed names (#686, #699).
    """
  end

  @doc """
  `value` if it is a usable salt for the config `key`, otherwise an
  `ArgumentError` that names the key.

  Public so the refusal can be tested: the salts are compile-time, so a test
  cannot hand `options/1` a bad one.

  The check cannot be left to Plug, because Plug treats the two salts
  differently. A `nil` `:signing_salt` raises inside `Plug.Session.COOKIE`, but
  a `nil` `:encryption_salt` is read as "sign, don't encrypt", silently, on
  both write and read. The cookie stays tamper-proof but its contents become
  readable by anyone holding it, which undoes #217. And `nil` is the value a
  natural override produces: `config :kiln_cms, :session_encryption_salt,
  System.get_env("SESSION_ENCRYPTION_SALT")` in `config/project.exs` compiles to
  `nil` when a release's build stage does not export that variable, which it
  usually does not. `compile_env/3`'s default applies only to an *absent* key,
  never to one present as `nil`.

  A blank string is refused alongside `nil`, for the reason every other setting
  treats `FOO=` as unset: it is what an empty variable leaves behind.

      iex> KilnCMSWeb.SessionCookie.salt!(:session_signing_salt, "Dsoh9oKb")
      "Dsoh9oKb"
  """
  @spec salt!(atom(), term()) :: String.t()
  def salt!(key, value) when is_atom(key) do
    if is_binary(value) and String.trim(value) != "" do
      value
    else
      raise ArgumentError, """
      config :kiln_cms, #{inspect(key)} must be a non-empty string, got: #{inspect(value)}

      It is combined with secret_key_base to derive the session cookie's keys.
      Plug does not refuse a nil :encryption_salt: it quietly signs the cookie
      without encrypting it, so the session becomes readable client-side (#217).
      If this comes from System.get_env/1, note that it is compile-time config,
      read while the release is built, not when it boots (#1326).
      """
    end
  end

  @doc """
  The `Plug.Session` options for a given `:secure_session_cookie` setting.

  The whole cookie lives here rather than in `KilnCMSWeb.Endpoint` so that the
  production shape — which no non-production build ever constructs — can be
  asserted directly: `options(true)` is what a release emits, whatever the
  compiling environment.

  The session is signed (tamper-proof) *and* encrypted, so its contents are not
  readable client-side either — defense-in-depth for anything put in the session
  (#217). Both salts derive keys from `secret_key_base`; rotating either
  invalidates existing sessions. The salts themselves default to this
  repository's own values but are `config :kiln_cms, :session_signing_salt` /
  `:session_encryption_salt` overrides away from it (#1326) — set in a
  downstream overlay's `config/project.exs`, since compile-time config is the
  only kind `KilnCMSWeb.Endpoint`'s `@session_options` reads. A salt that is not
  a non-empty string raises (`salt!/2`), and because the endpoint calls this in
  a module attribute, it fails the build.

  A non-boolean raises rather than being coerced. It is read through
  `Application.compile_env/3`, so this fails the build — but a downstream
  overlay's `config/project.exs` is loaded last and could reasonably wire the
  flag to `System.get_env/1`, and `"false"` is truthy: coercing it would pair
  `Secure` with the *bare* name, which is the one combination this module exists
  to make impossible.
  """
  @spec options(term()) :: keyword()
  def options(secure?) do
    if is_boolean(secure?) do
      [
        store: :cookie,
        key: key(secure?),
        signing_salt: salt!(:session_signing_salt, @signing_salt),
        encryption_salt: salt!(:session_encryption_salt, @encryption_salt),
        same_site: "Lax",
        http_only: true,
        # `__Host-` is honoured only at `Path=/` and only without a `Domain`.
        # Pinned rather than inherited from Plug's default, so a later edit has
        # to state the intent to break it.
        path: "/",
        secure: secure?
      ]
    else
      raise ArgumentError, """
      config :kiln_cms, :secure_session_cookie must be a boolean, got: #{inspect(secure?)}

      It sets both the session cookie's `Secure` attribute and its `__Host-`
      prefix, which browsers only honour together. A non-boolean cannot be
      coerced safely: any non-empty string is truthy, so "false" would mark the
      cookie `Secure` under the unprefixed name (#686).
      """
    end
  end
end
