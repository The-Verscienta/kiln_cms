defmodule KilnCMS.CMS.SiteRobots do
  @moduledoc """
  A site's `/robots.txt` rules (#2469): which crawlers may fetch which paths,
  and the two AI presets.

    * `block_ai_training` — disallow `/` for the crawlers that collect pages
      to train AI models (`KilnCMS.BotClass.ai_training_tokens/0`).
    * `block_ai_agents` — also disallow `/` for AI search indexers and the
      fetchers an assistant sends when a person asks about a page
      (`KilnCMS.BotClass.ai_agent_tokens/0`). Separate, because it takes the
      site out of those answers too.
    * `rules` — the admin's own groups (`KilnCMS.CMS.RobotsRule`).

  The token lists are code, not columns: a release that learns a new AI
  crawler updates every site that turned the preset on.

  Per org, like `SiteSecurityTxt`: each site has its own host and its own
  robots.txt. Served by `KilnCMSWeb.SitemapController.robots/2` through
  `KilnCMS.RobotsTxt`, which caches the row and renders the file; edited at
  `/editor/robots-txt` (`KilnCMSWeb.RobotsTxtLive`).

  ## No row, today's file

  A site with no row serves what every site served before #2469: every
  crawler allowed, plus the Sitemap lines. So does a site whose row cannot be
  read (logged, not cached): a robots.txt that fails with a 5xx is read by
  Google as "disallow everything", which would take the site out of search
  for an infrastructure hiccup.

  ## Public read

  The row is the file, and the file is served to anyone, so the read policy is
  `:public` (the `SiteSecurityTxt` reasoning). Writes are org-admin, as on
  every `KilnCMS.CMS.OrgSettings` resource: which crawlers may index the site
  is a decision for the whole site.

  ## The file is line-oriented

  Every value is written after a `Field: ` prefix, one per line, so a value
  carrying a line break would add a directive of its own — a `Disallow: /`
  under someone else's group, or a `Sitemap:` pointing elsewhere.
  `KilnCMS.CMS.Validations.RobotsTxt` holds every user agent and path to one
  line of printable ASCII at write time, and `KilnCMS.RobotsTxt.render/2`
  re-checks it at render time for a row that reached the table some other way.

  This is advice to crawlers, not access control: a crawler that ignores it
  still gets the pages. Refusing one is the IP block list's job (#2242), and
  what it may cost the site is the bot budgets' (#2243).
  """
  use KilnCMS.CMS.OrgSettings,
    table: "site_robots",
    accept: [:rules, :block_ai_training, :block_ai_agents],
    read: :public,
    admin_columns: [:block_ai_training, :block_ai_agents, :updated_at]

  # After COMMIT, like every delivery-facing settings bust — see the change.
  changes do
    change KilnCMS.CMS.Changes.BustRobotsTxt, on: [:create, :update, :destroy]
  end

  validations do
    validate KilnCMS.CMS.Validations.RobotsTxt
  end

  attributes do
    attribute :block_ai_training, :boolean do
      allow_nil? false
      default false
      public? true
    end

    attribute :block_ai_agents, :boolean do
      allow_nil? false
      default false
      public? true
    end

    # In the admin's order; rendered in that order after the preset group.
    attribute :rules, {:array, KilnCMS.CMS.RobotsRule} do
      allow_nil? false
      default []
      public? true
      constraints max_length: KilnCMS.RobotsTxt.max_rules()
    end
  end
end
