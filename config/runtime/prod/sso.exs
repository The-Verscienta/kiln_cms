import Config

# A fragment of config/runtime.exs, evaluated by it inside its
# `config_env() == :prod` guard — nothing here applies in dev or test. It sits
# at the position this block always occupied; evaluation ORDER matters, see the
# header of config/runtime.exs before moving anything.

# OIDC SSO settings (#331) — only read when the strategy was compiled in
# (`config :kiln_cms, :sso_oidc, enabled: true`). OIDC_ISSUER is the
# provider's base URL (discovery at /.well-known/openid-configuration);
# OIDC_REDIRECT_URI is this site's callback base, e.g.
# "https://cms.example.com/auth". OIDC_LABEL (optional) is the provider's name
# on the sign-in page's button: "Sign in with <label>".
# OIDC_ID_TOKEN_ALG (optional, #4002) is the one algorithm its ID tokens must be
# signed with: RS256 (the default) or ML-DSA-65. Any other value raises; a
# runtime that can't verify ML-DSA-65 is refused when the application starts
# (`KilnCMS.Accounts.OperatorSso.check_boot!/2`).
# OIDC_MFA_MAX_AGE (optional, ADR 0125): whole seconds, 1 to 86400. When set,
# a sign-in whose ID token has "mfa" in `amr` and an `auth_time` no older than
# this is not asked for Kiln's own code. Unset, Kiln always asks. Anything else
# raises.
if Application.get_env(:kiln_cms, :sso_oidc, [])[:enabled] do
  config :kiln_cms, :sso_oidc,
    enabled: true,
    client_id: System.get_env("OIDC_CLIENT_ID"),
    client_secret: System.get_env("OIDC_CLIENT_SECRET"),
    base_url: System.get_env("OIDC_ISSUER"),
    redirect_uri: System.get_env("OIDC_REDIRECT_URI"),
    label: System.get_env("OIDC_LABEL"),
    id_token_alg:
      KilnCMS.Accounts.OperatorSso.env_id_token_alg!(System.get_env("OIDC_ID_TOKEN_ALG")),
    mfa_max_age: KilnCMS.Accounts.OperatorSso.env_mfa_max_age!(System.get_env("OIDC_MFA_MAX_AGE"))
end
