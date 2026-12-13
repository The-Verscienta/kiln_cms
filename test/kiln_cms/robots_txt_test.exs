defmodule KilnCMS.RobotsTxtTest do
  @moduledoc """
  A site's robots.txt rules (#2469): who may write them, what a value may
  contain, how the file is rendered, and that the renderer never writes a
  value that could forge a directive.

  `async: false` — the resolver writes the shared Cachex.
  """
  use KilnCMS.DataCase, async: false

  import ExUnit.CaptureLog
  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts.User
  alias KilnCMS.BotClass
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteRobots
  alias KilnCMS.RobotsTxt
  alias KilnCMS.RobotsTxt.Settings

  @sitemaps ["https://example.com/sitemap.xml"]

  setup do
    org = org("robots")
    on_exit(fn -> KilnCMS.Cache.bust_robots_txt(org.id) end)
    %{org: org, admin: user(:admin)}
  end

  defp user(role) do
    Ash.Seed.seed!(User, %{
      email: "robots-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: "x",
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp rule(user_agent, opts \\ []) do
    %{
      user_agent: user_agent,
      allow: Keyword.get(opts, :allow, []),
      disallow: Keyword.get(opts, :disallow, [])
    }
  end

  defp save(attrs, ctx), do: CMS.save_site_robots(attrs, actor: ctx.admin, tenant: ctx.org)

  defp error_text({:error, error}), do: Exception.message(error)

  describe "policies" do
    test "an admin may write it", ctx do
      assert {:ok, row} = save(%{block_ai_training: true}, ctx)
      assert row.block_ai_training
    end

    test "an editor, a viewer and an anonymous visitor may not", %{org: org} do
      for actor <- [user(:editor), user(:viewer), nil] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.save_site_robots(%{block_ai_training: true}, actor: actor, tenant: org)
      end

      assert {:ok, []} = CMS.list_site_robots(tenant: org, authorize?: false)
    end

    test "an editor may not reset it", ctx do
      row = CMS.save_site_robots!(%{block_ai_training: true}, actor: ctx.admin, tenant: ctx.org)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.reset_site_robots(row, actor: user(:editor), tenant: ctx.org)
    end

    test "anyone may read it: the row is the public file", ctx do
      save(%{block_ai_training: true}, ctx)
      assert {:ok, [_row]} = CMS.list_site_robots(actor: nil, tenant: ctx.org)
    end

    test "one site's row is not another's", ctx do
      save(%{rules: [rule("Googlebot", disallow: ["/a"])]}, ctx)
      other = org("robots-other")
      assert {:ok, []} = CMS.list_site_robots(actor: nil, tenant: other)
    end
  end

  describe "validation" do
    test "a line break in a user agent or a path is refused", ctx do
      for bad <- [
            rule("Googlebot\nDisallow: /", disallow: ["/a"]),
            rule("Googlebot", disallow: ["/a\nSitemap: https://evil.test/s.xml"]),
            rule("Googlebot", disallow: ["/a\rUser-agent: *"]),
            rule("Googlebot", allow: ["/a\u2028b"]),
            rule("Googlebot", disallow: ["/a\u0085b"])
          ] do
        assert {:error, _} = result = save(%{rules: [bad]}, ctx)
        assert error_text(result) =~ "must be one", inspect(bad)
      end

      assert {:ok, []} = CMS.list_site_robots(tenant: ctx.org, authorize?: false)
    end

    test "a path must start with / and hold no space, # or non-ASCII", ctx do
      for path <- ["private", "/a b", "/a#b", "/café", "/a$b", "https://x.test/"] do
        assert {:error, _} = result = save(%{rules: [rule("Googlebot", disallow: [path])]}, ctx)
        assert error_text(result) =~ "starting with /", path
      end
    end

    test "* and a final $ are allowed in a path", ctx do
      assert {:ok, _row} =
               save(%{rules: [rule("Googlebot", disallow: ["/*.pdf$", "/search*", "/"])]}, ctx)
    end

    test "a user agent is a token or *, without a version", ctx do
      for agent <- ["GPTBot/1.0", "Mozilla 5.0", "Bot:x", "a;b"] do
        assert {:error, _} = result = save(%{rules: [rule(agent, disallow: ["/"])]}, ctx)
        assert error_text(result) =~ "user-agent token", agent
      end

      assert {:ok, _row} = save(%{rules: [rule("*", disallow: ["/tmp/"])]}, ctx)
    end

    test "a rule needs a path", ctx do
      assert {:error, _} = result = save(%{rules: [rule("Googlebot")]}, ctx)
      assert error_text(result) =~ "at least one"
    end

    test "two rules for one crawler are refused, whatever the case", ctx do
      assert {:error, _} =
               result =
               save(
                 %{rules: [rule("GPTBot", disallow: ["/a"]), rule("gptbot", disallow: ["/b"])]},
                 ctx
               )

      assert error_text(result) =~ "more than one rule"
    end

    test "the counts and lengths are capped", ctx do
      too_many = for i <- 1..(RobotsTxt.max_rules() + 1), do: rule("Bot#{i}", disallow: ["/"])
      assert {:error, _} = save(%{rules: too_many}, ctx)

      paths = for i <- 1..(RobotsTxt.max_paths() + 1), do: "/p#{i}"
      assert {:error, _} = save(%{rules: [rule("Googlebot", disallow: paths)]}, ctx)

      long = "/" <> String.duplicate("a", RobotsTxt.max_path_bytes())
      assert {:error, _} = save(%{rules: [rule("Googlebot", disallow: [long])]}, ctx)

      agent = String.duplicate("a", RobotsTxt.max_user_agent_bytes() + 1)
      assert {:error, _} = save(%{rules: [rule(agent, disallow: ["/"])]}, ctx)
    end
  end

  describe "render/2" do
    test "no rules is the file every site served before: every crawler allowed" do
      assert RobotsTxt.render(%Settings{}, @sitemaps) ==
               "User-agent: *\nAllow: /\n\nSitemap: https://example.com/sitemap.xml\n"
    end

    test "an unreadable row renders the same allow-all file" do
      assert RobotsTxt.render(:unavailable, @sitemaps) == RobotsTxt.render(%Settings{}, @sitemaps)
    end

    test "the training preset disallows every training token in one group" do
      body = RobotsTxt.render(%Settings{block_ai_training: true}, @sitemaps)

      for token <- BotClass.ai_training_tokens(), do: assert(body =~ "User-agent: #{token}\n")
      for token <- BotClass.ai_agent_tokens(), do: refute(body =~ "User-agent: #{token}\n")

      [preset, star | _] = String.split(body, "\n\n")
      assert String.ends_with?(preset, "Disallow: /")
      assert star == "User-agent: *\nAllow: /"
    end

    test "the second switch blocks the agent tokens and implies the first" do
      body = RobotsTxt.render(%Settings{block_ai_agents: true}, @sitemaps)

      for token <- BotClass.ai_training_tokens() ++ BotClass.ai_agent_tokens(),
          do: assert(body =~ "User-agent: #{token}\n")
    end

    test "order: presets, the admin's groups, then *, then the sitemaps" do
      settings = %Settings{
        block_ai_training: true,
        rules: [
          rule("*", disallow: ["/tmp/"]),
          rule("Googlebot", allow: ["/"], disallow: ["/search"]),
          rule("bingbot", disallow: ["/drafts/"])
        ]
      }

      groups = settings |> RobotsTxt.render(@sitemaps) |> String.split("\n\n")

      assert [preset, google, bing, star, sitemap] = groups
      assert preset =~ "User-agent: GPTBot"
      assert google == "User-agent: Googlebot\nAllow: /\nDisallow: /search"
      assert bing == "User-agent: bingbot\nDisallow: /drafts/"
      assert star == "User-agent: *\nDisallow: /tmp/"
      assert sitemap == "Sitemap: https://example.com/sitemap.xml\n"
    end

    test "an admin rule for a preset token merges into one group that still disallows /" do
      settings = %Settings{
        block_ai_training: true,
        rules: [rule("gptbot", allow: ["/blog/"])]
      }

      body = RobotsTxt.render(settings, @sitemaps)

      # One group names it (case-insensitively), and it keeps the preset's `/`.
      assert body =~ "User-agent: gptbot\nAllow: /blog/\nDisallow: /\n"
      refute body =~ "User-agent: GPTBot\n"
      assert body =~ "User-agent: ClaudeBot\n"
    end

    test "an admin Allow: / for a preset token is written as is (it lifts the preset)" do
      body =
        RobotsTxt.render(
          %Settings{block_ai_training: true, rules: [rule("CCBot", allow: ["/"])]},
          @sitemaps
        )

      assert body =~ "User-agent: CCBot\nAllow: /\nDisallow: /\n"
    end

    test "a value that could forge a line is dropped, not written" do
      settings = %Settings{
        rules: [
          rule("Evil\nUser-agent: *", disallow: ["/"]),
          rule("Googlebot", disallow: ["/ok", "/x\nSitemap: https://evil.test/s.xml", "/a#b"]),
          rule("bingbot", disallow: ["/y\r\nDisallow: /"])
        ]
      }

      body = RobotsTxt.render(settings, @sitemaps)

      refute body =~ "evil.test"
      refute body =~ "Evil"
      refute body =~ "bingbot"
      refute body =~ "#"
      assert body =~ "User-agent: Googlebot\nDisallow: /ok\n\n"
      assert body =~ "User-agent: *\nAllow: /\n"
    end

    test "a seeded row that skipped the validation still renders safely", ctx do
      Ash.Seed.seed!(
        SiteRobots,
        %{rules: [%{user_agent: "Googlebot", allow: [], disallow: ["/a\nDisallow: /"]}]},
        tenant: ctx.org.id
      )

      body = ctx.org |> RobotsTxt.resolve() |> RobotsTxt.render(@sitemaps)
      refute body =~ "Disallow: /\n"
      refute body =~ "Googlebot"
    end

    test "the worst case the caps allow is under the 500 KiB crawlers read" do
      rules =
        for i <- 1..RobotsTxt.max_rules() do
          # Distinct, maximum-length paths and tokens, so nothing is deduplicated.
          paths =
            for j <- 1..RobotsTxt.max_paths() do
              prefix = "/#{i}-#{j}-"
              prefix <> String.duplicate("a", RobotsTxt.max_path_bytes() - byte_size(prefix))
            end

          agent = "Bot#{i}-"

          agent =
            agent <> String.duplicate("x", RobotsTxt.max_user_agent_bytes() - byte_size(agent))

          rule(agent, allow: paths, disallow: paths)
        end

      body = RobotsTxt.render(%Settings{block_ai_agents: true, rules: rules}, @sitemaps)
      assert body =~ "Bot50-"
      assert byte_size(body) < 500 * 1024
    end
  end

  describe "resolve/1" do
    test "a site with no row resolves to no rules", ctx do
      assert RobotsTxt.resolve(ctx.org) == %Settings{}
    end

    test "a save is served on the next read, not after the TTL", ctx do
      assert %Settings{block_ai_training: false} = RobotsTxt.resolve(ctx.org)

      save(%{block_ai_training: true, rules: [rule("Googlebot", disallow: ["/a"])]}, ctx)

      assert %Settings{block_ai_training: true, rules: [%{user_agent: "Googlebot"}]} =
               RobotsTxt.resolve(ctx.org)
    end

    test "a reset is served on the next read too", ctx do
      row = CMS.save_site_robots!(%{block_ai_training: true}, actor: ctx.admin, tenant: ctx.org)
      assert %Settings{block_ai_training: true} = RobotsTxt.resolve(ctx.org)

      CMS.reset_site_robots!(row, actor: ctx.admin, tenant: ctx.org)
      assert RobotsTxt.resolve(ctx.org) == %Settings{}
    end

    test "a read that fails is :unavailable, logged and not cached", ctx do
      save(%{block_ai_training: true}, ctx)
      KilnCMS.Cache.bust_robots_txt(ctx.org.id)

      log =
        capture_log(fn ->
          assert :unavailable =
                   RobotsTxt.with_read(fn _org_id -> raise "pool timeout" end, fn ->
                     RobotsTxt.resolve(ctx.org)
                   end)
        end)

      assert log =~ "robots.txt"
      assert KilnCMS.Cache.peek(KilnCMS.Cache.robots_txt_key(ctx.org.id)) == nil
      # The next read, once the row can be read, is the site's own rules.
      assert %Settings{block_ai_training: true} = RobotsTxt.resolve(ctx.org)
    end
  end
end
