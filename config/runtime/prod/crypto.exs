import Config

# A fragment of config/runtime.exs, evaluated by it inside its
# `config_env() == :prod` guard — nothing here applies in dev or test. It sits
# at the position this block always occupied; evaluation ORDER matters, see the
# header of config/runtime.exs before moving anything.

# KILN_CRYPTO_PROFILE (#3822): `pq_preferred` (the default) or `pq_required`,
# which refuses classical key exchange on the links Kiln opens to Postgres,
# mail relays, backup destinations and webhooks. By default it also leaves the
# submitted answers out of form notification mail (#3826) and the detail out of
# push notifications (#3825) and of workflow and task mail. See
# `KilnCMS.Crypto.TLS`, `KilnCMS.Forms.NotificationContents`,
# `KilnCMS.Push.Payload`, `KilnCMS.Notifications.MailContents` and
# docs/security-posture.md#post-quantum-key-exchange. Any other value raises:
# a typo must not leave a node meant to be strict running classical. The later
# fragments (database.exs, mailer.exs) read the variable the same way, since
# this config isn't set until runtime.exs has finished.
config :kiln_cms, KilnCMS.Crypto.TLS, profile: KilnCMS.Crypto.TLS.env_profile!()
