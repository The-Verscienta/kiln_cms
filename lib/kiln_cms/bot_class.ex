defmodule KilnCMS.BotClass do
  @moduledoc """
  Which kind of client a request's `User-Agent` says it is (#2243), for the
  per-class ceilings inside the `:delivery` rate-limit bucket
  (`KilnCMS.BotBudgets`, `KilnCMSWeb.Plugs.RateLimit`).

  Five classes: `:search_engine`, `:ai_crawler`, `:declared_bot`, `:empty` and
  `:browser`. This is **cost control, not security**: a user agent is whatever
  the client typed, so anyone can claim to be Googlebot or a browser. Nothing
  here grants access, and a higher ceiling for a class is a higher ceiling for
  anyone who spoofs it. Checking a search-engine claim against DNS is
  `KilnCMS.CrawlerVerification` (#2254), keyed by `search_engine/1`.

  ## The order

  The first stage that matches decides:

    1. **AI crawler** names (`GPTBot`, `ClaudeBot`, `CCBot`,
       `Google-CloudVertexBot`, …) → `:ai_crawler`.
    2. **Search engine** names (`Googlebot`, `bingbot`, `DuckDuckBot`,
       `SeznamBot`, …) → `:search_engine`. Only an engine Kiln can check is
       here: each has a row in `KilnCMS.CrawlerVerification.Engines`.
    3. A user agent that matched **both** 1 and 2 is `:declared_bot`: it claims
       two things at once, so it gets neither class's ceiling.
    4. **Scripting libraries and headless browsers** (`curl/`, `python-requests/`,
       `HeadlessChrome`, …) and the curated link-preview fetchers
       (`facebookexternalhit`, `Twitterbot`, `Slackbot`, …), and named crawlers
       that do not end in bot or that send a browser-shaped string
       (`GoogleOther`, `AdsBot-Google`, `Yeti`, `Qwantbot`, `Sogou web spider`) →
       `:declared_bot`.
    5. **A `compatible;` product token ending in bot, crawler, spider or
       scraper** (`(compatible; ExampleBot/1.0; …)`, also `ExampleBot-Mobile`)
       → `:declared_bot`, browser-shaped or not. This is how a crawler that
       borrows a browser's string still declares itself. Real phone user
       agents put the model in the platform parentheses without `compatible;`
       (`CUBOT_X30`), so they are not caught; a string that placed a model
       right after `compatible;` would be read as a bot.
    6. **Browser-shaped** (`Mozilla/5.0 (` with `AppleWebKit/`, `Gecko/` or
       `Trident/`) → `:browser`.
    7. A generic **product token ending in bot, crawler, spider or scraper**,
       followed by `/`, `;`, `)`, `+` or the end → `:declared_bot`. Not applied
       to a browser-shaped user agent (stage 6 has already answered), so a
       phone model or an app name inside a real browser's string cannot demote
       it.
    8. **Anything else that is not empty** → `:browser`. Media players
       (`AppleCoreMedia`, `stagefright`, `ExoPlayerLib`, VLC, Roku), native
       HTTP stacks (`CFNetwork`, `Dalvik`, `okhttp`) and old or unusual browsers
       land here, because an unknown client is far more often a person's device
       than a scraper, and a scraper that wants to look like a browser can.

  A missing, empty or all-whitespace user agent is `:empty`.

  Matching is case-insensitive and byte-oriented (no `u` flag), so invalid
  UTF-8 cannot raise, and only the first 512 bytes are looked at.

  ## Tokens that never reach this

  `Google-Extended` and `Applebot-Extended` are robots.txt product tokens only:
  Google and Apple crawl with their ordinary user agents and read those tokens
  to decide what the content may be used for. No request carries them, so
  there is nothing to classify; control them in robots.txt.

  ## Search engines that are not here

  A search engine joins `:search_engine` only when its vendor documents a way
  to check a request is theirs (a reverse-DNS domain or a published IP list).
  An engine with nothing to check against would be a claim no one can prove
  false, and the 404 guard gives each client making such claims a window's
  `threshold` of them free before it counts any (the claim tally,
  `KilnCMS.Security.ScannerGuard`), so typing its name would double a
  scanner's misses. Naver's `Yeti` and Sogou's spiders publish no such
  domain, so they are `:declared_bot`. So is `Qwantbot`, until its reverse-DNS
  domain is confirmed from Qwant's own documentation: a wrong domain would
  prove the real crawler's claims false.

  ## Adding a name

  The lists are curated here, not configured: what an operator configures is
  each class's ceiling, never its membership. Adding a token is a code change
  with a test row in `test/kiln_cms/bot_class_test.exs`. A new search engine
  also needs its row in `KilnCMS.CrawlerVerification.Engines`: its reverse-DNS
  domains, its published IP range list, or both.
  """

  @type t :: :search_engine | :ai_crawler | :declared_bot | :empty | :browser

  @typedoc "A search engine `search_engine/1` can name."
  @type engine ::
          :google | :bing | :duckduckgo | :baidu | :yandex | :apple | :seznam | :mojeek

  @classes [:browser, :search_engine, :ai_crawler, :declared_bot, :empty]

  # Only this much of a user agent is matched. Real ones are well under 300
  # bytes; the cap bounds the regex work a 10 KB header could ask for.
  @max_bytes 512

  # One compiled regex per stage, held in module attributes so each match runs
  # the precompiled pattern. No `u` flag anywhere: matching is over bytes, so a
  # header that is not valid UTF-8 matches nothing rather than raising.
  @ai_crawler ~r/\b(?:GPTBot|ChatGPT-User|OAI-SearchBot|ClaudeBot|Claude-User|Claude-SearchBot|anthropic-ai|CCBot|PerplexityBot|Perplexity-User|Bytespider|Amazonbot|meta-externalagent|meta-externalfetcher|DuckAssistBot|MistralAI-User|Google-CloudVertexBot)\b/i

  # The search engines and the user-agent tokens that name each, in one table
  # so `search_engine/1` and crawler verification (#2254) agree on who is who.
  # `Googlebot` also covers `Googlebot-Image`, `-News` and `-Video` (the hyphen
  # is a word boundary), and `Storebot-Google` is Google Shopping's crawler,
  # one of the common crawlers Google verifies like Googlebot. Each engine
  # needs a row in `KilnCMS.CrawlerVerification.Engines`; an engine with
  # nothing to verify it by does not belong here (see the moduledoc).
  @search_engines [
    google: ~w(Googlebot Google-InspectionTool Storebot-Google),
    bing: ~w(bingbot),
    duckduckgo: ~w(DuckDuckBot),
    baidu: ~w(Baiduspider),
    yandex: ~w(YandexBot),
    apple: ~w(Applebot),
    seznam: ~w(SeznamBot),
    mojeek: ~w(MojeekBot)
  ]

  @search_tokens Enum.flat_map(@search_engines, fn {_engine, tokens} -> tokens end)

  # Token (lowercased) → engine, for reading back which engine a match named.
  @engine_by_token Map.new(
                     for {engine, tokens} <- @search_engines, token <- tokens do
                       {String.downcase(token), engine}
                     end
                   )

  @search_engine Regex.compile!(
                   "\\b(?:" <> Enum.map_join(@search_tokens, "|", &Regex.escape/1) <> ")\\b",
                   "i"
                 )

  # Scripting tools, headless browsers, and named fetchers that do not need the
  # generic token to be caught (some send a browser-shaped string). `okhttp` is
  # deliberately absent: it is the HTTP stack of native Android apps, which
  # play `/media/:id/stream` for a person. `GoogleOther` (Google's generic
  # research fetcher, no product) and `AdsBot-Google` (ad landing-page checks,
  # verified only under google.com, which crawler verification refuses) are
  # Google's but not search; `Yeti` (Naver), `Qwantbot` and Sogou's spiders
  # are search engines Kiln cannot verify yet.
  @declared ~r/(?:(?<![a-z0-9_.\-])(?:curl|Wget|python-requests|Python-urllib|python-httpx|aiohttp|Go-http-client|Java|libwww-perl|Scrapy|axios|node-fetch|PostmanRuntime|Apache-HttpClient|req)\/|\b(?:HeadlessChrome|PhantomJS|facebookexternalhit|Twitterbot|Slackbot|LinkedInBot|Discordbot|PetalBot|AhrefsBot|SemrushBot|GoogleOther|AdsBot-Google|Qwantbot|Sogou(?: [a-z]+)? spider)\b|\bYeti\/)/i

  # `compatible;` (after `(` or `;`) and a product token ending in
  # bot/crawler/spider/scraper, followed by `/`, `;`, `)`, `+`, `-`, a space
  # or the end. Read before the browser shape, so a crawler that wraps its name
  # in a browser's string is still a bot. A device model sits in the platform
  # parentheses without `compatible;`, so a real `CUBOT_X30` string is not read
  # here (one that put the model right after `compatible;` would be).
  @compatible_bot ~r/[(;]\s*compatible;\s*[a-z0-9._\-]*(?:bot|crawler|spider|scraper)(?:[\/;)+\s\-]|\z)/i

  @browser_shaped ~r/\AMozilla\/5\.0 \(.*(?:AppleWebKit\/|Gecko\/|Trident\/)/i

  # A product token that ends in bot/crawler/spider/scraper, starting at the
  # start of the string or after a space, `(`, `;` or `+`, and followed by `/`,
  # `;`, `)`, `+` or the end. The terminators are what keep a phone model
  # ("CUBOT P80") and a version suffix ("-bot7") out.
  @generic_bot ~r/(?:\A|[\s(;+])[a-z0-9._\-]*(?:bot|crawler|spider|scraper)(?:[\/;)+]|\z)/i

  # The robots.txt presets of `/editor/robots-txt` (#2469), as product tokens.
  # Here, beside the classifier's own list, so a release that learns a new AI
  # crawler updates both; never stored in a site's row, so every site's preset
  # follows the release. `test/kiln_cms/bot_class_test.exs` pins that each
  # token a request can carry is classified as a bot.
  #
  # Training: crawlers whose fetches feed model training. `anthropic-ai` is
  # Anthropic's retired token, kept because old opt-outs still name it;
  # `Google-Extended` and `Applebot-Extended` are robots.txt-only tokens (see
  # "Tokens that never reach this").
  @ai_training_tokens ~w(GPTBot ClaudeBot anthropic-ai Google-Extended Applebot-Extended
                         CCBot meta-externalagent Bytespider)

  # AI search indexers and the fetchers an assistant sends when a person asks
  # about a page. Blocking them takes the site out of those answers as well,
  # so it is a second, separate switch. Vendors say some user-triggered
  # fetchers (`ChatGPT-User`, `Perplexity-User`, `meta-externalfetcher`) may
  # not honour robots.txt at all.
  @ai_agent_tokens ~w(OAI-SearchBot ChatGPT-User Claude-SearchBot Claude-User PerplexityBot
                      Perplexity-User meta-externalfetcher DuckAssistBot MistralAI-User)

  @doc """
  The robots.txt product tokens of crawlers that collect pages to train AI
  models: the "Block AI training" preset of a site's robots.txt (#2469).
  """
  @spec ai_training_tokens() :: [String.t()]
  def ai_training_tokens, do: @ai_training_tokens

  @doc """
  The robots.txt product tokens of AI search indexers and assistant fetchers:
  the "Also block AI search and assistants" preset (#2469).
  """
  @spec ai_agent_tokens() :: [String.t()]
  def ai_agent_tokens, do: @ai_agent_tokens

  @doc "Every class `classify/1` can answer, browser first."
  @spec classes() :: [t()]
  def classes, do: @classes

  @doc "Every engine `search_engine/1` can answer, in table order."
  @spec engines() :: [engine()]
  def engines, do: Keyword.keys(@search_engines)

  @doc """
  Which search engine a `User-Agent` names, when `classify/1` makes it
  `:search_engine`; `nil` for every other class (so a user agent that names an
  AI crawler too, which is `:declared_bot`, names no engine). When it names
  more than one engine, the leftmost name wins.

  This says what the client *claims*. `KilnCMS.CrawlerVerification` is what
  checks the claim against DNS.

      iex> KilnCMS.BotClass.search_engine("Mozilla/5.0 (compatible; bingbot/2.0)")
      :bing

      iex> KilnCMS.BotClass.search_engine("GPTBot/1.0 Googlebot/2.1")
      nil
  """
  @spec search_engine(term()) :: engine() | nil
  def search_engine(user_agent) do
    with :search_engine <- classify(user_agent),
         [token] <- Regex.run(@search_engine, truncate(user_agent), capture: :first) do
      Map.fetch!(@engine_by_token, String.downcase(token))
    else
      _ -> nil
    end
  end

  @doc """
  The class of a `User-Agent` value. Anything that is not a binary, and any
  binary that is empty or only whitespace, is `:empty`.
  """
  @spec classify(term()) :: t()
  def classify(user_agent) when is_binary(user_agent) do
    case user_agent |> truncate() |> String.trim() do
      "" -> :empty
      ua -> classify_present(ua)
    end
  end

  def classify(_not_a_binary), do: :empty

  defp classify_present(ua) do
    case {Regex.match?(@ai_crawler, ua), Regex.match?(@search_engine, ua)} do
      {true, true} -> :declared_bot
      {true, false} -> :ai_crawler
      {false, true} -> :search_engine
      {false, false} -> classify_unnamed(ua)
    end
  end

  defp classify_unnamed(ua) do
    cond do
      Regex.match?(@declared, ua) -> :declared_bot
      Regex.match?(@compatible_bot, ua) -> :declared_bot
      Regex.match?(@browser_shaped, ua) -> :browser
      Regex.match?(@generic_bot, ua) -> :declared_bot
      true -> :browser
    end
  end

  defp truncate(ua) when byte_size(ua) > @max_bytes, do: binary_part(ua, 0, @max_bytes)
  defp truncate(ua), do: ua
end
