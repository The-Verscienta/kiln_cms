defmodule KilnCMS.Challenge.Providers.Turnstile do
  @moduledoc """
  Cloudflare Turnstile (#2249), a built-in human-verification provider and
  the recommended one.

  Recommended over reCAPTCHA (`KilnCMS.Challenge.Providers.Recaptcha`) for
  what it adds to a page's Content-Security-Policy and what it asks of
  people: one origin, `https://challenges.cloudflare.com`, in `script-src`
  and `frame-src`, which serves nothing but the widget; and a check that
  most visitors never have to click.

  ## Verification

  `POST https://challenges.cloudflare.com/turnstile/v0/siteverify` with the
  secret and the token (and the client address only when the operator turned
  `send_remote_ip` on), through `KilnCMS.Challenge.Siteverify`. A pass reports
  the hostname and the action the token was solved for, and the core refuses
  one solved on someone else's page that uses the same site key, or on this
  deployment's form for another purpose (`KilnCMS.Challenge.verify/4`).
  Turnstile always reports the action, so an answer without one is refused.

  ## Cloudflare's test keys

  Cloudflare publishes
  [test keys](https://developers.cloudflare.com/turnstile/troubleshooting/testing/)
  that always pass, always fail or force an interactive check
  (`test_site_key?/1`, `test_secret?/1`). A pass with a test secret reports
  `example.com` as the hostname and no action, so a real deployment refuses
  it. On a development machine the operator can opt in to them
  (`test_keys: true`, `KilnCMS.Challenge`); the core then passes
  `test_keys: true` here and an answer without an action is accepted. Only
  that one rule is relaxed: an answer naming another action is still refused.
  """
  use Kiln.Challenge.Provider

  alias KilnCMS.Challenge.Siteverify

  @origin "https://challenges.cloudflare.com"
  @verify_url @origin <> "/turnstile/v0/siteverify"

  @test_site_keys ~w(
    1x00000000000000000000AA
    2x00000000000000000000AB
    1x00000000000000000000BB
    2x00000000000000000000BB
    3x00000000000000000000FF
  )

  @test_secrets ~w(
    1x0000000000000000000000000000000AA
    2x0000000000000000000000000000000AA
    3x0000000000000000000000000000000AA
  )

  @doc false
  # Where `KilnCMS.Challenge.probe_outage/1` sends its probe.
  @spec verify_url() :: String.t()
  def verify_url, do: @verify_url

  @impl true
  def id, do: "turnstile"

  @impl true
  def label, do: "Cloudflare Turnstile"

  @impl true
  def widget,
    do: %{
      script_url: @origin <> "/turnstile/v0/api.js?render=explicit",
      global: "turnstile",
      # Our own hidden input carries the token; Turnstile's default one would
      # post a second copy.
      render_options: %{"response-field" => false},
      action_option: "action",
      response_field: "cf-turnstile-response"
    }

  @impl true
  def csp_sources, do: %{script_src: [@origin], frame_src: [@origin], connect_src: []}

  @impl true
  def verify(token, opts) do
    Siteverify.verify(@verify_url, token, opts,
      require_action: Keyword.get(opts, :test_keys) != true
    )
  end

  @doc "Whether `key` is one of Cloudflare's published test site keys."
  @spec test_site_key?(term()) :: boolean()
  def test_site_key?(key), do: key in @test_site_keys

  @doc "Whether `secret` is one of Cloudflare's published test secret keys."
  @spec test_secret?(term()) :: boolean()
  def test_secret?(secret), do: secret in @test_secrets
end
