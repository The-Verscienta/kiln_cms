import Config

# Activates the RankScore overlay. The core's config/config.exs imports
# config/project.exs as its last step, so copy this file there:
#
#     cp projects/rankscore/project.exs config/project.exs   # dev
#     docker build --build-arg PROJECT=rankscore .           # image
#
# Config lists are replaced, not merged. `ash_domains` is the core's list plus
# `Rankscore.Imports`: re-sync it with config/config.exs when you move the
# core pin, or `mix ash.codegen` offers to drop the missing domain's tables.
# A site with its own overlay adds the domain and the plugin to its own
# config/project.exs instead of using this file (README.md).
#
# `content_domains` lists it too because `mix kiln.plugins.doctor` requires
# every plugin domain there. It has no content types and no API types, so
# nothing is exposed (test/sync_test.exs checks both API specs).
config :kiln_cms,
  ash_domains: [
    KilnCMS.Accounts,
    KilnCMS.CMS,
    KilnCMS.Analytics,
    KilnCMS.Firing,
    KilnCMS.History,
    KilnCMS.SearchIndex,
    KilnCMS.Mail,
    KilnCMS.Notifications,
    KilnCMS.Newsletter,
    KilnCMS.Automation,
    KilnCMS.Billing,
    KilnCMS.Backups,
    KilnCMS.Federation,
    KilnCMS.Experiments,
    KilnCMS.Social,
    KilnCMS.Security,
    Rankscore.Imports
  ],
  content_domains: [KilnCMS.CMS, Rankscore.Imports]

# In test the core's suite needs its own fixture plugins; see the same block
# in projects/example/project.exs. A real overlay doesn't name them.
if config_env() == :test do
  config :kiln_cms, :plugins, [KilnCMS.FixturePlugin, KilnDepFixture.Plugin, Rankscore.Plugin]
else
  config :kiln_cms, :plugins, [Rankscore.Plugin]
end
