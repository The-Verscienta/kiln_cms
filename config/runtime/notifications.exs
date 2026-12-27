import Config

# A fragment of config/runtime.exs, evaluated by it. Evaluation ORDER matters
# there: see the header of config/runtime.exs before moving anything.

# KILN_WORKFLOW_MAIL_CONTENTS: `full` or `minimal`, what review, publishing,
# comment and task mail says. Unset leaves it to KILN_CRYPTO_PROFILE. A typo
# raises, as it does there. See `KilnCMS.Notifications.MailContents`.
#
# Not in test: runtime.exs loads after test.exs and wins, so an exported
# variable would change what the suite's mail says.
if config_env() != :test do
  if mode = KilnCMS.Notifications.MailContents.env_mode!() do
    config :kiln_cms, KilnCMS.Notifications.MailContents, mode: mode
  end
end
