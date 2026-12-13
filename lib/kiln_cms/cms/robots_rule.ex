defmodule KilnCMS.CMS.RobotsRule do
  @moduledoc """
  One group of a site's robots.txt (#2469), embedded in
  `KilnCMS.CMS.SiteRobots`' `rules` (one jsonb column on the site's row, D3):

    * `user_agent` — a robots.txt product token (`Googlebot`, `GPTBot`) or `*`
      for every crawler no other group names;
    * `allow` — paths this crawler may fetch, each starting with `/`;
    * `disallow` — paths it may not.

  Rendered as `User-agent:`, then `Allow:` and `Disallow:` lines
  (RFC 9309). Which values are allowed is `KilnCMS.RobotsTxt`'s rule, applied
  when the row is written (`KilnCMS.CMS.Validations.RobotsTxt`) and again when
  the file is rendered. There is no `Crawl-delay`: it is not in RFC 9309 and
  the major crawlers ignore it; what a crawler may cost the site is
  `KilnCMS.BotBudgets`' job.
  """
  use Ash.Resource, data_layer: :embedded

  actions do
    defaults [:read, :destroy, create: [:user_agent, :allow, :disallow]]

    update :update do
      primary? true
      accept [:user_agent, :allow, :disallow]
    end
  end

  attributes do
    attribute :user_agent, :string do
      allow_nil? false
      public? true
      constraints max_length: KilnCMS.RobotsTxt.max_user_agent_bytes()
    end

    attribute :allow, {:array, :string} do
      allow_nil? false
      default []
      public? true

      constraints max_length: KilnCMS.RobotsTxt.max_paths(),
                  items: [max_length: KilnCMS.RobotsTxt.max_path_bytes()]
    end

    attribute :disallow, {:array, :string} do
      allow_nil? false
      default []
      public? true

      constraints max_length: KilnCMS.RobotsTxt.max_paths(),
                  items: [max_length: KilnCMS.RobotsTxt.max_path_bytes()]
    end
  end
end
