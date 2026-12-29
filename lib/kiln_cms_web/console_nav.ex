defmodule KilnCMSWeb.ConsoleNav do
  @moduledoc """
  The console's navigation, as data (#1319).

  Three surfaces read this list, so they are the same list by construction:

    * the sidebar (`Layouts.console_nav/1`) draws it;
    * the Configure hub (`KilnCMSWeb.ConfigureLive`, `/editor/configure`) lists
      the admin screens with the one-line description each carries;
    * the ⌘K palette (`KilnCMSWeb.SearchPaletteLive`) searches it.

  A screen added here is reachable from all three the day it is added, and one
  an actor may not open is absent from all three. The alternative — a second,
  palette- or hub-shaped copy of the item list — is the shape that goes stale
  silently, and this codebase has been bitten by it before (the editor `@`
  roster, #1431).

  `nav/2` returns:

    * `:author` — the day-to-day editorial screens, drawn ungrouped at the top.
    * `:hub` — the Configure hub link, for an admin; `nil` for anyone else.
    * `:configure_groups` — the configuration screens, in collapsible sections.
      The last one is `operator?: true`: the instance-wide screens (Team, Accounts,
      Billing, Mail, API keys, Backups, System) that `platform_admin_user?/1`
      gates, set apart because "restore last night's backup" and "fix a typo in
      a footer" are not the same job. Every item in it is `platform: true`, so
      for anyone else it empties and is dropped — the band is never half
      day-to-day admin.
    * `:plugin` — whatever plugins contributed, drawn last.

  Every configuration item carries a `:description` (what the screen is *for*,
  which a sidebar link cannot say) and `:keywords` (the words someone would
  type who does not know the screen's name — "rss", "dkim", "passkey").
  `rank/2` matches them, for both the hub's filter and the palette.

  Group `key`s are not decoration: the sidebar's collapse state is stored
  against them in `localStorage` and applied from `<html data-nav-collapsed>`,
  and `assets/css/app.css` carries one rule per key. `console_nav_test.exs`
  fails if a key here has no rule there.
  """

  use Gettext, backend: KilnCMSWeb.Gettext
  use KilnCMSWeb, :verified_routes

  alias KilnCMS.Accounts.Scoping
  alias KilnCMSWeb.LiveUserAuth

  @doc """
  The nav for `user` on `org`, already filtered to what they may open.

  `org` may be nil: `Layouts.console/1` declares `attr :current_org, :map,
  default: nil`, so nil is inside that component's contract and is resolved
  here, not by the tenant resolver (which raises on a missing assign, #563).
  """
  def nav(user, org) do
    # Effective capability tier on the CURRENT site (#419) — a global editor
    # demoted (or promoted) by an org membership sees the nav for that tier.
    # The tier only picks which links render; every action behind them
    # re-authorizes against the real org, so a wrong answer here is cosmetic.
    # One that can't be read gives the links that ask for no tier: this runs while a
    # page is drawn, where nothing could hold the page (`KilnCMSWeb.AccessHold`).
    role =
      case Scoping.fetch_tier(user, org || KilnCMS.Accounts.default_org_id()) do
        {:ok, tier} -> tier
        {:error, _unreadable} -> :none
      end

    # The instance-wide consoles gate their pages on the GLOBAL role
    # (#419/#1160), not on the per-org tier above. A per-org admin passes
    # `role == :admin` and would be shown links those pages only bounce, so the
    # links ask the same predicate the pages do.
    platform_admin? = LiveUserAuth.platform_admin_user?(user)

    %{
      author: author_items(),
      hub: if(role == :admin, do: hub_item()),
      configure_groups: configure_groups(role, platform_admin?),
      plugin: plugin_items(role)
    }
  end

  # The author screens a writer opens most days. Taxonomy, Menus, Releases,
  # Translations, Analytics and Links are real work too, but periodic work —
  # set up a menu, plan a release, read last month's numbers — and each is one
  # ⌘K away (and back in the sidebar with "Show all tools"). Calendar stays
  # because it is where scheduled work is seen; Inbox and Tasks because they
  # are "what is waiting for me".
  @essential_keys [:overview, :content, :media, :calendar, :tasks, :inbox]

  @doc """
  The nav as the SIDEBAR draws it for `user` — `nav/2` filtered by the user's
  sidebar preset (`User.nav_preset`).

    * `:everything` — `nav/2` unchanged, plus `pinned: []` and `hidden_screens: []`.
    * `:essentials` — the daily author screens, the Configure hub for an admin,
      and `:pinned`: **Your settings**, plus whichever screen is `active` when
      the preset would otherwise hide it, so nobody lands on a page the sidebar
      pretends is not there. Configure sections and plugin items are dropped.

  Only the sidebar reads this. The Configure hub and the ⌘K palette read
  `nav/2` / `destinations/2`, so a preset hides a link, never a screen.
  """
  def sidebar(user, org, active \\ nil) do
    nav = nav(user, org)

    case preset(user) do
      :essentials -> essentials(nav, active)
      :everything -> nav |> Map.put(:pinned, []) |> Map.put(:hidden_screens, [])
    end
  end

  @doc """
  The user's sidebar preset. Anything but an explicit `:essentials` — no user, a
  user struct from before the column, a field policy's `%Ash.ForbiddenField{}` —
  draws everything: a missing link is worse than a long list.
  """
  def preset(%{nav_preset: :essentials}), do: :essentials
  def preset(_user), do: :everything

  defp essentials(nav, active) do
    grouped = Enum.flat_map(nav.configure_groups, & &1.items)
    settings = Enum.find(grouped, &(&1.key == :settings))
    # A configure screen the reader is on (Menus is an author item; Redirects
    # is grouped) — shown where the preset would hide it.
    stray = active && Enum.find(grouped, &(&1.key == active and &1.key != :settings))

    %{
      nav
      | author: Enum.filter(nav.author, &(&1.key in @essential_keys or on_page?(&1, active))),
        configure_groups: [],
        plugin: []
    }
    |> Map.put(:pinned, Enum.reject([stray, settings], &is_nil/1))
    |> Map.put(:hidden_screens, hidden_screens(grouped, nav.hub))
  end

  # The screens an admin goes looking for that Essentials drops from the
  # sidebar (#2144), as the labels the actor can actually open — read from the
  # nav map, so a screen that moves, is renamed or is gated for this actor
  # changes (or leaves) the hint with it. Only for someone who has the Configure
  # hub to send them to.
  @hint_keys [:forms, :webhooks, :api_keys, :trash]

  defp hidden_screens(_grouped, nil), do: []

  defp hidden_screens(grouped, _hub) do
    for key <- @hint_keys, item = Enum.find(grouped, &(&1.key == key)), do: item.label
  end

  defp on_page?(_item, nil), do: false
  defp on_page?(item, active), do: item.key == active

  @doc """
  Every console screen `user` may open on `org`, flattened for the ⌘K palette.

  Each grouped entry carries the `section` it sits under, so a result can say
  where the screen lives — "Backups · Operations" answers "am I about to touch
  the instance?" before the click, not after.
  """
  def destinations(user, org) do
    %{author: author, hub: hub, configure_groups: groups, plugin: plugin} = nav(user, org)

    grouped =
      Enum.flat_map(groups, fn group ->
        Enum.map(group.items, &Map.put(&1, :section, group.label))
      end)

    Enum.map(author ++ List.wrap(hub) ++ grouped ++ plugin, &Map.put(&1, :haystack, haystack(&1)))
  end

  @doc """
  The screen one level up from the console screen keyed `key` — where the
  "←" crumb above its heading points (#1680).

  Read off the same nav the sidebar draws, so a crumb cannot disagree with it:

    * a screen in a Configure section goes back to the Configure hub, at that
      section (`/editor/configure#configure-group-<section>`);
    * anything else — an author screen, or a configure screen for someone the
      hub is not shown to — goes back to Home.

  Returns `%{label: String.t(), path: String.t()}`.
  """
  def parent(user, org, key) do
    %{author: author, hub: hub, configure_groups: groups} = nav(user, org)
    group = hub && Enum.find(groups, fn group -> Enum.any?(group.items, &(&1.key == key)) end)

    case group do
      %{key: group_key} ->
        %{label: hub.label, path: hub.path <> "#configure-group-#{group_key}"}

      _ ->
        home = Enum.find(author, &(&1.key == :overview))
        %{label: home.label, path: home.path}
    end
  end

  @doc """
  The destinations that answer `query`, best first (see `rank/2`).

  Plain substring matching, not the trigram search the content half of the
  palette runs: this list is ~30 items an admin half-remembers the name or the
  subject of, and an admin who types "back" wants Backups at the first
  keystroke, not after a ranking pass.
  """
  def search(query, user, org, opts \\ []), do: user |> destinations(org) |> match(query, opts)

  @doc """
  `search/4` over destinations the caller already holds — what the palette
  runs on each keystroke, so the nav is built and normalized once per session
  rather than once per search.
  """
  def match(destinations, query, opts \\ []) do
    limit = Keyword.get(opts, :limit, 6)

    destinations
    |> Enum.map(&{rank(&1, query), &1})
    |> Enum.reject(fn {rank, _item} -> is_nil(rank) end)
    |> Enum.sort_by(fn {rank, item} -> {rank, elem(haystack_of(item), 0)} end)
    |> Enum.take(limit)
    |> Enum.map(fn {_rank, item} -> item end)
  end

  @doc """
  Whether one screen answers `query`, and how well: `0`–`2`, lower is better,
  or `nil` for no match. A blank query matches nothing.

    * `0` — the name starts with the query;
    * `1` — the name contains it;
    * `2` — its section, description or a keyword contains it.

  So the screen called Mail leads for "mail", ahead of Newsletter, which only
  carries "email" as a keyword. The hub asks only whether the answer is `nil`
  (it keeps the map's own order); the palette sorts by it. Both asking this one
  function is the point: a screen the hub's filter finds and the palette does
  not is the kind of divergence nobody notices until they are looking for it.

  Case- and accent-insensitive, so "Traducciones" is found by "traduc" once a
  locale spells a label with an accent the admin skips.
  """
  def rank(item, query) do
    needle = normalize(query)
    {label, context} = haystack_of(item)

    cond do
      needle == "" -> nil
      String.starts_with?(label, needle) -> 0
      String.contains?(label, needle) -> 1
      Enum.any?(context, &String.contains?(&1, needle)) -> 2
      true -> nil
    end
  end

  # The normalized label and match context, precomputed by `destinations/2`;
  # built on demand for an item that did not come from there (the hub's).
  defp haystack_of(item), do: Map.get_lazy(item, :haystack, fn -> haystack(item) end)

  defp haystack(item) do
    context = [
      Map.get(item, :section, ""),
      Map.get(item, :description, "") | Map.get(item, :keywords, [])
    ]

    {normalize(item.label), Enum.map(context, &normalize/1)}
  end

  defp normalize(nil), do: ""

  defp normalize(text) do
    text
    |> String.downcase()
    |> String.normalize(:nfd)
    |> String.replace(~r/[\x{0300}-\x{036f}]/u, "")
    |> String.trim()
  end

  defp author_items do
    multi_locale? = length(KilnCMS.I18n.locales()) > 1

    [
      %{
        key: :overview,
        label: gettext("Home"),
        path: ~p"/editor/overview",
        icon: "hero-squares-2x2"
      },
      %{key: :content, label: gettext("Content"), path: ~p"/editor", icon: "hero-document-text"},
      %{key: :media, label: gettext("Media"), path: ~p"/media", icon: "hero-photo"},
      %{key: :taxonomy, label: gettext("Taxonomy"), path: ~p"/editor/taxonomy", icon: "hero-tag"},
      # Derived organization (#1596), beside the taxonomy it reads. Only with
      # semantic search on: on a default install the whole workstream is
      # invisible, rather than a page of empty states.
      KilnCMS.Organize.enabled?() &&
        %{
          key: :organize,
          label: gettext("Organize"),
          path: ~p"/editor/organize",
          icon: "hero-sparkles"
        },
      %{key: :menus, label: gettext("Menus"), path: ~p"/editor/menus", icon: "hero-bars-3"},
      %{
        key: :calendar,
        label: gettext("Calendar"),
        path: ~p"/editor/calendar",
        icon: "hero-calendar-days"
      },
      # `badge:` — the sidebar draws the viewer's open-task count beside it
      # (`KilnCMSWeb.NavBadge`). The hub and ⌘K ignore the key.
      %{
        key: :tasks,
        label: gettext("Tasks"),
        path: ~p"/editor/tasks",
        icon: "hero-clipboard-document-check",
        badge: :tasks
      },
      # The notification inbox (#1320), next to Tasks: both answer "what is
      # waiting for me", and the bell in the top bar is the glance while this
      # is the list.
      %{
        key: :inbox,
        label: gettext("Inbox"),
        path: ~p"/editor/inbox",
        icon: "hero-inbox"
      },
      # Content releases (#500) — editorial planning, so it sits with the author
      # group next to the calendar it plots onto, not with the admin tools. The
      # admin-only half (schedule/publish/roll back) is gated on the page.
      %{
        key: :releases,
        label: gettext("Releases"),
        path: ~p"/editor/releases",
        icon: "hero-rocket-launch"
      },
      multi_locale? &&
        %{
          key: :translations,
          label: gettext("Translations"),
          path: ~p"/editor/translations",
          icon: "hero-language"
        },
      %{
        key: :analytics,
        label: gettext("Analytics"),
        path: ~p"/editor/analytics",
        icon: "hero-chart-bar"
      },
      # Search synonyms (A7), beside the analytics whose zero-result searches
      # are what they answer. Editorial: an editor writes and switches off
      # rules; deleting one is an admin's (the resource policy).
      %{
        key: :search_synonyms,
        label: gettext("Search synonyms"),
        path: ~p"/editor/search-synonyms",
        icon: "hero-arrows-right-left",
        keywords: ["synonyms", "aliases", "search", "alternate names", "zero results"]
      },
      # Outbound broken links (#474). In the author group, not the admin one:
      # fixing a dead citation is editorial work. The opt-in switch on the page
      # is what admins own.
      %{
        key: :links,
        label: gettext("Links"),
        path: ~p"/editor/links",
        icon: "hero-link-slash"
      },
      # The SEO bulk editor (#2259). Editorial, beside the link report: the
      # page writes through each document's own Save, so its policies decide.
      %{
        key: :seo_bulk,
        label: gettext("SEO bulk editor"),
        path: ~p"/editor/seo",
        icon: "hero-magnifying-glass-circle",
        keywords: ["seo", "meta description", "titles", "keyphrase", "bulk", "yoast"]
      }
    ]
    |> Enum.filter(& &1)
  end

  # The console had twenty-odd configuration screens and no screen that WAS
  # configuration (#1319). The hub is that screen; it holds no settings itself.
  defp hub_item,
    do: %{
      key: :configure,
      label: gettext("Configure"),
      path: ~p"/editor/configure",
      icon: "hero-cog-6-tooth",
      description: gettext("Every settings screen, and what each one is for."),
      # "site settings" is what someone looking for site configuration types;
      # "settings" alone rightly leads with Your settings (a name match).
      keywords: ["settings", "site settings", "site", "preferences", "admin", "options"]
    }

  # Deliberately labelled for the person, not the site: the complaint behind
  # #1319 was that the one screen called "Settings" is per-user, so site
  # configuration looked like it had no home. The hub is that home; this is
  # what is left, and it says whose it is.
  defp account_group,
    do: %{
      key: :account,
      label: gettext("Account"),
      items: [
        %{
          key: :settings,
          label: gettext("Your settings"),
          path: ~p"/editor/settings",
          icon: "hero-user-circle",
          description: gettext("Your profile, password, two-factor, passkeys and notifications."),
          keywords: ["profile", "password", "2fa", "totp", "passkey", "notifications", "me"]
        }
      ]
    }

  defp configure_groups(:admin, platform_admin?) do
    [
      %{
        key: :content_model,
        label: gettext("Content model"),
        items: [
          %{
            key: :types,
            label: gettext("Content types"),
            path: ~p"/editor/types",
            icon: "hero-cube",
            description: gettext("New types of document, without a code change."),
            keywords: ["type", "schema", "structure", "collection"]
          },
          %{
            key: :fields,
            label: gettext("Fields"),
            path: ~p"/editor/fields",
            icon: "hero-adjustments-horizontal",
            description: gettext("Typed custom fields on a content type."),
            keywords: ["custom fields", "metadata", "schema", "attribute"]
          },
          # Next to Content types, not down with Mail: what a feed carries is a
          # statement about content types, and the "has a public index" switch
          # this page defers to lives two items up (#719).
          %{
            key: :feeds,
            label: gettext("Feeds"),
            path: ~p"/editor/feeds",
            icon: "hero-rss",
            description: gettext("Which types syndicate, and whether in full."),
            keywords: ["rss", "atom", "syndication", "json feed"]
          },
          %{
            key: :safety_fields,
            label: gettext("Safety fields"),
            path: ~p"/editor/safety-fields",
            icon: "hero-shield-check",
            description:
              gettext("Which fields need a severity when a published edit changes them."),
            keywords: ["severity", "critical", "notable", "routine", "change", "safety"]
          }
        ]
      },
      %{
        key: :capture,
        label: gettext("Capture"),
        items: [
          %{
            key: :forms,
            label: gettext("Forms"),
            path: ~p"/editor/forms",
            icon: "hero-clipboard-document-list",
            description: gettext("Public forms and the submissions they collect."),
            keywords: ["submission", "contact", "survey", "input"]
          },
          %{
            key: :funnels,
            label: gettext("Funnels"),
            path: ~p"/editor/funnels",
            icon: "hero-funnel",
            description: gettext("Ordered content steps, and where readers drop out."),
            keywords: ["conversion", "steps", "journey", "drop-off"]
          },
          # Content experiments (#982). Beside Funnels: both are "measure what
          # this content does", and an experiment's goal can be a funnel.
          %{
            key: :experiments,
            label: gettext("Experiments"),
            path: ~p"/editor/experiments",
            icon: "hero-beaker",
            description: gettext("A/B a headline or a block, and promote the winner."),
            keywords: ["a/b", "variant", "test", "split"]
          },
          # Per-site claim checking (#857). Called "Claim checking" rather than
          # "Compliance", which is already the Governance page's subject and the
          # name of the editor panel this switches on — an admin looking for one
          # should not have to guess which of two items owns it.
          %{
            key: :compliance,
            label: gettext("Claim checking"),
            path: ~p"/editor/compliance",
            icon: "hero-scale",
            description: gettext("The claims vocabulary the editor panel checks against."),
            keywords: ["claims", "compliance", "regulated", "vocabulary", "publish gate"]
          }
        ]
      },
      %{
        key: :delivery,
        label: gettext("Delivery"),
        items: [
          %{
            key: :branding,
            label: gettext("Branding"),
            path: ~p"/editor/branding",
            icon: "hero-swatch",
            description: gettext("Name, logo, colours and the public theme."),
            # "site name", not "site settings": the hub is where a site-settings
            # search should land first, and a tie would sort Branding ahead.
            keywords: [
              "theme",
              "logo",
              "colours",
              "colors",
              "favicon",
              "appearance",
              "site name"
            ]
          },
          %{
            key: :code_injection,
            label: gettext("Code injection"),
            path: ~p"/editor/code-injection",
            icon: "hero-code-bracket",
            description: gettext("Custom CSS, scripts and the origins they may reach."),
            keywords: ["css", "javascript", "script", "analytics", "csp", "head", "footer"]
          },
          %{
            key: :redirects,
            label: gettext("Redirects"),
            path: ~p"/editor/redirects",
            icon: "hero-arrow-uturn-right",
            description: gettext("Where moved URLs point, and what visitors asked for in vain."),
            keywords: ["301", "404", "moved", "missing", "url"]
          },
          %{
            key: :slugs,
            label: gettext("Slugs"),
            path: ~p"/editor/slugs",
            icon: "hero-link",
            description: gettext("How URLs are built, and bulk regeneration."),
            keywords: ["url", "path", "permalink", "pathauto"]
          },
          # Delivery, not Content model: a chain decides what a reader is
          # *served*, on the site, the API and the menus alike.
          %{
            key: :locales,
            label: gettext("Locales"),
            path: ~p"/editor/locales",
            icon: "hero-language",
            description: gettext("What a missing translation falls back to."),
            keywords: ["locale", "language", "fallback", "translation", "i18n"]
          },
          %{
            key: :social,
            label: gettext("Social"),
            path: ~p"/editor/social",
            icon: "hero-megaphone",
            description: gettext("Bluesky and Mastodon accounts this site announces from."),
            keywords: ["bluesky", "mastodon", "announce", "sharing"]
          },
          # With Social rather than with Mail: both are "the site reaching an
          # audience that isn't on it right now". Mail is the transport under
          # this, and transport is an operator's screen.
          %{
            key: :newsletter,
            label: gettext("Newsletter"),
            path: ~p"/editor/newsletter",
            icon: "hero-envelope-open",
            description: gettext("Send a published post to your subscribers."),
            keywords: ["email", "subscribers", "broadcast", "campaign"]
          }
        ]
      },
      # What this site does elsewhere when its content changes (#1558 split
      # these out of Integrations, which is now the site's own accounts at
      # outside services and would otherwise run past seven items).
      %{
        key: :outbound,
        label: gettext("Outbound"),
        items: [
          %{
            key: :webhooks,
            label: gettext("Webhooks"),
            path: ~p"/editor/webhooks",
            icon: "hero-bolt",
            description: gettext("Signed POSTs to other services when content changes."),
            keywords: ["http", "callback", "signature", "endpoint", "slack"]
          },
          # ActivityPub federation (#967) — beside Webhooks: both are "what this
          # site tells other servers".
          %{
            key: :federation,
            label: gettext("Federation"),
            path: ~p"/editor/federation",
            icon: "hero-globe-alt",
            description: gettext("This site as an ActivityPub actor, and its followers."),
            keywords: ["activitypub", "fediverse", "mastodon", "followers", "actor"]
          },
          # IndexNow (#2257): what this site tells search engines on publish.
          %{
            key: :index_now,
            label: gettext("IndexNow"),
            path: ~p"/editor/indexnow",
            icon: "hero-magnifying-glass-circle",
            description: gettext("Tell search engines when a public page changes."),
            keywords: ["seo", "search engine", "bing", "yandex", "crawl", "index"]
          },
          # robots.txt (#2469): beside IndexNow, the other thing this site tells
          # crawlers. Not beside Bot budgets: Sign-in & access is at the cap.
          %{
            key: :robots_txt,
            label: gettext("robots.txt"),
            path: ~p"/editor/robots-txt",
            icon: "hero-document-check",
            description: gettext("Which crawlers may fetch which pages, and AI opt-outs."),
            keywords: [
              "robots",
              "crawler",
              "disallow",
              "ai",
              "gptbot",
              "claudebot",
              "google-extended",
              "training",
              "seo"
            ]
          },
          %{
            key: :automation,
            label: gettext("Automation"),
            path: ~p"/editor/automation",
            icon: "hero-cpu-chip",
            description: gettext("When something is published, do this."),
            keywords: ["rules", "trigger", "reaction", "workflow", "if this then that"]
          },
          # The signature content carries when it leaves (#3829). One set of keys
          # for every site, so platform admins only, though not in Operations:
          # that is at seven items.
          %{
            platform: true,
            key: :content_signing,
            label: gettext("Content signing"),
            path: ~p"/editor/content-signing",
            icon: "hero-finger-print",
            description:
              gettext("The keys that sign every site's published content, and rotating them."),
            keywords: [
              "provenance",
              "signature",
              "signing key",
              "rotate",
              "revoke",
              "ml-dsa",
              "rsa",
              "post-quantum",
              "c2pa",
              "verify"
            ]
          }
        ]
      },
      %{
        key: :integrations,
        label: gettext("Integrations"),
        items: [
          # A site's own object storage (#1559), with the site's other accounts
          # at outside services.
          %{
            key: :site_storage,
            label: gettext("Object storage"),
            path: ~p"/editor/site-storage",
            icon: "hero-circle-stack",
            description: gettext("The bucket this site's new uploads are stored in."),
            keywords: ["s3", "bucket", "r2", "b2", "minio", "media", "uploads", "cdn"]
          },
          # A site's own SMTP relay (#1322). Not beside Mail below: that is the
          # operator's transport for the whole deployment, platform-gated; this
          # is one site's provider and From address, and a site admin's to set.
          %{
            key: :site_mail,
            label: gettext("Outgoing mail"),
            path: ~p"/editor/site-mail",
            icon: "hero-paper-airplane",
            description: gettext("The mail provider and From address this site sends from."),
            keywords: ["smtp", "email", "relay", "sender", "from address", "postmark", "ses"]
          },
          # A site's own Web Push key (#1560), generated rather than entered.
          %{
            key: :site_push,
            label: gettext("Push notifications"),
            path: ~p"/editor/site-push",
            icon: "hero-bell-alert",
            description: gettext("The key this site's review notifications are signed with."),
            keywords: ["vapid", "web push", "notifications", "key", "rotate"]
          },
          # A site's own Meilisearch instance (#1558) — beside Outgoing mail:
          # both are a service of the site's own that its data is sent to.
          %{
            key: :site_search,
            label: gettext("Search instance"),
            path: ~p"/editor/site-search",
            icon: "hero-magnifying-glass-circle",
            description: gettext("Index this site's content into your own Meilisearch."),
            keywords: ["meilisearch", "index", "typo tolerance", "instant search", "reindex"]
          },
          # A site's own AI provider (#1557), beside its own mail relay: both
          # are this site's account at an outside service instead of the
          # deployment's.
          %{
            key: :site_ai,
            label: gettext("AI provider"),
            path: ~p"/editor/site-ai",
            icon: "hero-sparkles",
            description: gettext("The AI account and models this site's AI features use."),
            keywords: ["llm", "model", "api key", "openai", "anthropic", "assist", "ask"]
          },
          # A site's own human-verification account for its public forms (#2505).
          # Not under Sign-in & access: it never touches sign-in.
          %{
            key: :site_challenge,
            label: gettext("Human verification"),
            path: ~p"/editor/human-verification",
            icon: "hero-shield-check",
            description: gettext("The check this site's public forms ask visitors to complete."),
            keywords: ["captcha", "turnstile", "recaptcha", "challenge", "bot", "spam", "forms"]
          }
        ]
      },
      # How people sign in to this site and from where (#2248): split out of
      # Integrations and Organization, which were both at the seven-item cap.
      %{
        key: :access,
        label: gettext("Sign-in & access"),
        items: [
          # A site's own identity provider (#1561). Not with the operator's
          # `OIDC_*` provider, which has no screen: this one is a site admin's
          # to set, and is honoured only for the domains the site verified.
          %{
            key: :site_sso,
            label: gettext("Single sign-on"),
            path: ~p"/editor/site-sso",
            icon: "hero-finger-print",
            description: gettext("Your own identity provider on this site's sign-in page."),
            keywords: ["sso", "oidc", "openid connect", "okta", "entra", "identity provider"]
          },
          # How long a signed-in browser lasts on this site, and the button that
          # ends them all (#2246).
          %{
            key: :session_policy,
            label: gettext("Sessions"),
            path: ~p"/editor/sessions",
            icon: "hero-clock",
            description: gettext("Sign out idle browsers, or everyone signed in to this site."),
            keywords: [
              "session",
              "idle",
              "timeout",
              "inactivity",
              "sign out",
              "log out",
              "logout",
              "security",
              "every site",
              "instance"
            ]
          },
          # What happens when a new password is in a known breach (#2240).
          %{
            key: :password_policy,
            label: gettext("Password policy"),
            path: ~p"/editor/password-policy",
            icon: "hero-key",
            description: gettext("What happens when a new password is in a known breach."),
            keywords: ["password", "breach", "pwned", "hibp", "leaked", "compromised", "security"]
          },
          # Who has signed up and is waiting for an admin, and the switch that
          # makes them wait (#2251). Beside Password policy: both decide what a
          # sign-up gets.
          %{
            key: :registrations,
            label: gettext("Registrations"),
            path: ~p"/editor/registrations",
            icon: "hero-user-plus",
            description: gettext("Approve or reject people who sign up on this site."),
            keywords: [
              "registration",
              "sign up",
              "signup",
              "approval",
              "approve",
              "pending",
              "moderation",
              "new users"
            ]
          },
          # The networks the console and sign-in may be reached from (#2248).
          %{
            key: :admin_allowlist,
            label: gettext("Admin allowlist"),
            path: ~p"/editor/admin-allowlist",
            icon: "hero-shield-check",
            description: gettext("Networks that can open the console and sign in."),
            keywords: [
              "allowlist",
              "whitelist",
              "ip",
              "cidr",
              "vpn",
              "office",
              "network",
              "sign-in",
              "lockout"
            ]
          },
          # The addresses refused everywhere on the site (#2242), after the one
          # list that admits them to the console.
          %{
            key: :ip_blocks,
            label: gettext("Blocked addresses"),
            path: ~p"/editor/ip-blocks",
            icon: "hero-no-symbol",
            description: gettext("Refuse requests from an IP address or range."),
            keywords: ["ip", "block", "ban", "cidr", "firewall", "deny", "abuse"]
          },
          # Beside Blocked addresses: both decide what a client may cost the site,
          # one by address, this by what the client says it is (#2243).
          %{
            key: :bot_budgets,
            label: gettext("Bot budgets"),
            path: ~p"/editor/bot-budgets",
            icon: "hero-bug-ant",
            description: gettext("How many requests crawlers, bots and scripts may make."),
            keywords: [
              "bot",
              "crawler",
              "scraper",
              "user agent",
              "googlebot",
              "gptbot",
              "rate limit",
              "throttle"
            ]
          }
        ]
      },
      %{
        key: :organization,
        label: gettext("Organization"),
        items: [
          %{
            key: :governance,
            label: gettext("Governance"),
            path: ~p"/editor/governance",
            icon: "hero-shield-check",
            description: gettext("Content freshness, provenance and the audit record."),
            keywords: ["audit", "provenance", "witness", "freshness", "review cadence"]
          },
          # Which security settings are on, and what to fix first (#2252):
          # beside Governance, the other "how is this site doing" report.
          %{
            key: :security_posture,
            label: gettext("Security posture"),
            path: ~p"/editor/security-posture",
            icon: "hero-check-badge",
            description: gettext("Which security settings are on, and what to fix first."),
            keywords: [
              "security",
              "posture",
              "hardening",
              "checklist",
              "2fa",
              "score",
              "audit"
            ]
          },
          # Who must set up two-step sign-in, and who hasn't (#2247): after the
          # posture report whose `core.second_factor_required` check links here.
          # Organization, not Sign-in & access, which is at the seven-item cap.
          %{
            key: :second_factor_policy,
            label: gettext("Two-step sign-in"),
            path: ~p"/editor/two-factor",
            icon: "hero-device-phone-mobile",
            description:
              gettext("Require two-step sign-in for administrators, editors or everyone."),
            keywords: [
              "2fa",
              "mfa",
              "two-factor",
              "two-step",
              "totp",
              "authenticator",
              "passkey",
              "require",
              "enforce",
              "security"
            ]
          },
          # Organization, not Delivery: who answers for the site's security is a
          # statement about the organization, served as a file (#1873).
          %{
            key: :security_txt,
            label: gettext("Security contact"),
            path: ~p"/editor/security-txt",
            icon: "hero-shield-exclamation",
            description: gettext("Where researchers report a vulnerability: security.txt."),
            keywords: ["security.txt", "vulnerability", "disclosure", "rfc 9116", "contact"]
          },
          # Beside the other security screens: who did what, from where (#2241).
          %{
            key: :security_log,
            label: gettext("Security log"),
            path: ~p"/editor/security-log",
            icon: "hero-clipboard-document-list",
            description: gettext("Sign-ins, lockouts, roles and keys: who did what, from where."),
            keywords: [
              "audit",
              "log",
              "sign-in",
              "login",
              "lockout",
              "ip",
              "2fa",
              "retention",
              "events"
            ]
          },
          # Beside the log it is about: which of its events tell the site's
          # admins at once (#2245).
          %{
            key: :security_alerts,
            label: gettext("Security alerts"),
            path: ~p"/editor/security-alerts",
            icon: "hero-bell-alert",
            description: gettext("Which security events alert this site's admins."),
            keywords: [
              "alert",
              "notify",
              "notification",
              "new admin",
              "lockout",
              "failed sign-in",
              "2fa",
              "security"
            ]
          },
          %{
            key: :trash,
            label: gettext("Trash"),
            path: ~p"/editor/trash",
            icon: "hero-trash",
            description: gettext("Deleted content, restorable until it is purged."),
            keywords: ["deleted", "restore", "recycle", "archive"]
          }
        ]
      },
      # Above the operator band, not below it: anything after the band's rule
      # reads as part of the band.
      account_group(),
      # Operator-only, and drawn as such (#1319): every item here is
      # `platform: true`, so for anyone but a platform admin the section empties
      # and is dropped below. That is what makes the visual separation honest —
      # the band is never half day-to-day admin.
      %{
        key: :operations,
        label: gettext("Operations"),
        operator?: true,
        items: [
          %{
            platform: true,
            key: :team,
            label: gettext("Team"),
            path: ~p"/editor/team",
            icon: "hero-user-group",
            description: gettext("Who can author what, and under which role."),
            keywords: ["users", "members", "roles", "permissions", "rbac", "invite"]
          },
          # Beside Team, because the two answer adjacent questions: Team is who
          # may author on THIS site, Accounts is who has registered at all (#1462).
          # Platform-only for the same reason Team is — both are backed by
          # instance-wide resources whose policies key on the global role.
          %{
            platform: true,
            key: :accounts,
            label: gettext("Accounts"),
            path: ~p"/editor/accounts",
            icon: "hero-identification",
            description: gettext("Everyone registered on this instance, and their access."),
            keywords: [
              "registrations",
              "users",
              "temporary role",
              "grant",
              "password reset",
              "erase"
            ]
          },
          %{
            platform: true,
            key: :billing,
            label: gettext("Billing"),
            path: ~p"/editor/billing",
            icon: "hero-credit-card",
            description: gettext("The payment provider, and the tiers readers can buy."),
            keywords: ["payments", "stripe", "memberships", "tiers", "subscriptions"]
          },
          %{
            platform: true,
            key: :mail,
            label: gettext("Mail"),
            path: ~p"/editor/mail",
            icon: "hero-envelope",
            description: gettext("How this instance sends email, and its DNS records."),
            keywords: ["smtp", "dkim", "spf", "dmarc", "delivery", "sending"]
          },
          %{
            platform: true,
            key: :api_keys,
            label: gettext("API keys"),
            path: ~p"/editor/api-keys",
            icon: "hero-key",
            description: gettext("Headless access to the delivery and authoring APIs."),
            keywords: ["token", "headless", "mcp", "graphql", "json:api", "integration"]
          },
          %{
            platform: true,
            key: :backups,
            label: gettext("Backups"),
            path: ~p"/editor/backups",
            icon: "hero-archive-box",
            description:
              gettext("The database and uploaded media, and when they were last saved."),
            keywords: ["restore", "snapshot", "dump", "disaster recovery", "schedule", "cron"]
          },
          %{
            platform: true,
            key: :system,
            label: gettext("System"),
            path: ~p"/editor/system",
            icon: "hero-server-stack",
            description: gettext("This instance's version, plugins and health."),
            keywords: ["version", "update", "upgrade", "plugins", "health", "status"]
          }
        ]
      }
    ]
    |> drop_hidden(platform_admin?)
  end

  # A non-admin gets their own settings and nothing else; the site-level
  # screens all gate on `:admin` at the router.
  defp configure_groups(_role, platform_admin?),
    do: drop_hidden([account_group()], platform_admin?)

  # Drop the platform-only items for anyone else, then any group left empty.
  defp drop_hidden(groups, platform_admin?) do
    groups
    |> Enum.map(&%{&1 | items: visible_items(&1.items, platform_admin?)})
    |> Enum.reject(&(&1.items == []))
  end

  defp visible_items(items, true = _platform_admin?), do: items
  defp visible_items(items, false), do: Enum.reject(items, &Map.get(&1, :platform, false))

  defp plugin_items(role) do
    for item <- Kiln.Plugins.nav_items(), plugin_visible?(item, role) do
      %{key: nil, label: item.label, path: item.path, icon: "hero-puzzle-piece"}
    end
  end

  @doc """
  Whether a plugin nav item is visible to `tier`: `:editor` admits admins too,
  mirroring the core links; `:viewer`/`:none` see neither. The console sidebar,
  the palette and the public header all ask this one predicate.
  """
  def plugin_visible?(%{role: :admin}, tier), do: tier == :admin
  def plugin_visible?(%{role: :editor}, tier), do: tier in [:editor, :admin]
  def plugin_visible?(_item, _tier), do: false
end
