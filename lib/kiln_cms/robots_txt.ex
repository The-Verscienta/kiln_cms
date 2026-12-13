defmodule KilnCMS.RobotsTxt do
  @moduledoc """
  A site's `/robots.txt` (#2469): the cached read of its
  `KilnCMS.CMS.SiteRobots` row, the renderer, and the value rules the
  write-time validation and the renderer share.

  Not `KilnCMSWeb.Robots`, which is the per-document `noindex`/`nofollow`
  directive (#2256): that one says whether a page may be indexed once fetched,
  this one says which paths a crawler should fetch at all.

  `resolve/1` answers the site's `Settings`, or `:unavailable` when the row
  could not be read (logged by `KilnCMS.OrgSettings`, not cached). `render/2`
  takes either and the Sitemap URLs; `:unavailable` renders the same file as a
  site with no row, every crawler allowed. A crawler reads a 5xx robots.txt as
  "disallow everything", so a failed read must never become one.

  ## What the file says, in order

    1. The **preset group**: one group naming every token of the AI presets
       the site turned on (`KilnCMS.BotClass.ai_training_tokens/0`, and with
       `block_ai_agents` `ai_agent_tokens/0` too), with `Disallow: /`.
       RFC 9309 §2.2.1 lets one group name several user agents.
    2. The admin's own groups, in their order. A token that is also in a
       preset is left out of the preset group and gets `Disallow: /` added to
       the admin's group instead. RFC 9309 §2.2.1 tells a crawler to combine
       every group that names it, but older parsers take the first one only;
       one group per token reads the same to both, and the admin's `Allow`
       paths still win over `Disallow: /` by the longest match. An admin
       `Allow: /` ties with it, and a tie goes to the least restrictive rule
       (RFC 9309 §2.2.2), so an admin rule that allows `/` for a preset token
       lifts the preset for that one crawler: the admin's explicit word wins.
    3. The `User-agent: *` group: the admin's `*` rule if there is one, or
       `Allow: /`. It is last because it is the fallback for every crawler
       the groups above do not name.
    4. The Sitemap lines, which the caller passes.

  ## Why every value is re-checked when rendering

  Every line is `Field: value`. A value containing a line break would be a
  directive of its own, so `user_agent?/1` and `path?/1` are the rule at
  write time (`KilnCMS.CMS.Validations.RobotsTxt`) and again here, where a
  value that fails is dropped instead of written, and a group left with no
  lines is dropped with it. A row seeded or restored around the validation
  can then still not inject a line.
  """

  alias KilnCMS.Accounts.Organization
  alias KilnCMS.BotClass

  @ttl :timer.minutes(5)

  @read_override {__MODULE__, :read_override}

  # The caps (#2469). Google reads the first 500 KiB of a robots.txt; at these
  # limits the admin's groups stay well under it: 50 × 40 × ~210 bytes.
  @max_rules 50
  @max_paths 20
  @max_path_bytes 200
  @max_user_agent_bytes 64

  # A product token: letters, digits, `_`, `-` and `.` (RFC 9309 allows
  # letters, `_` and `-`; real tokens such as `360Spider` carry digits). A `/`
  # is refused on purpose: `GPTBot/1.0` is a user-agent header, not a token,
  # and crawlers match the token alone.
  @user_agent ~r/\A[A-Za-z0-9._\-]+\z/

  # A path: `/` and then printable, non-space ASCII only, so nothing that can
  # end a line (CR, LF, NEL, U+2028/9) or hide in one. Non-ASCII paths must be
  # percent-encoded, as RFC 9309 §2.2.2 says crawlers compare them. `#` is
  # refused because it starts a comment: `Disallow: /a#b` is read as
  # `Disallow: /a`, which blocks more than was written. `*` (any characters)
  # is allowed anywhere and `$` (end of the URL) only last, the two special
  # characters of RFC 9309 §2.2.3.
  @path ~r/\A\/[\x21\x22\x25-\x7E]*\$?\z/

  defmodule Settings do
    @moduledoc "The resolved, render-ready values of a site's robots.txt."
    defstruct block_ai_training: false, block_ai_agents: false, rules: []

    @type rule :: %{user_agent: String.t(), allow: [String.t()], disallow: [String.t()]}

    @type t :: %__MODULE__{
            block_ai_training: boolean(),
            block_ai_agents: boolean(),
            rules: [rule()]
          }
  end

  @doc "Most groups a site may write."
  @spec max_rules() :: pos_integer()
  def max_rules, do: @max_rules

  @doc "Most `Allow` (and, separately, `Disallow`) paths one group may hold."
  @spec max_paths() :: pos_integer()
  def max_paths, do: @max_paths

  @doc "Longest path, in bytes."
  @spec max_path_bytes() :: pos_integer()
  def max_path_bytes, do: @max_path_bytes

  @doc "Longest user-agent token, in bytes."
  @spec max_user_agent_bytes() :: pos_integer()
  def max_user_agent_bytes, do: @max_user_agent_bytes

  @doc """
  The site's resolved robots.txt settings, cached per org and busted by
  `KilnCMS.CMS.Changes.BustRobotsTxt` after a write; `:unavailable` when the
  row could not be read.
  """
  @spec resolve(Organization.t()) :: Settings.t() | :unavailable
  def resolve(%Organization{id: org_id}) do
    # The row is world-readable by policy; the system actor needs no grant of
    # its own (the `KilnCMS.SecurityTxt` read). `authorize_with: :error` keeps
    # a later, narrower read policy from caching a refusal as "no rules".
    actor = KilnCMS.OrgSettings.system(:robots_txt)

    # Taken here, in the caller, for the reason `KilnCMS.OrgSettings` gives
    # for the actor: a cache miss runs `read` on a Cachex courier process.
    read =
      Process.get(@read_override) ||
        (&KilnCMS.CMS.list_site_robots(tenant: &1, actor: actor, authorize_with: :error))

    KilnCMS.OrgSettings.resolve(org_id,
      cache_key: KilnCMS.Cache.robots_txt_key(org_id),
      ttl: @ttl,
      read: read,
      build: &build/1,
      fallback: fn -> :unavailable end,
      label: "robots.txt"
    )
  end

  @doc false
  # Test seam: run `fun` with this process's `resolve/1` reading the row
  # through `read` (`org_id -> {:ok, rows} | {:error, term}`, or raising), so a
  # test can make the read fail for real and see the fallback. The row is
  # `read: :public`, so taking the actor away (`KilnCMS.OrgSettings.with_actor/3`)
  # cannot refuse it. Process-local; nothing on a request path calls it.
  @spec with_read(fun(), (-> result)) :: result when result: term()
  def with_read(read, fun) when is_function(read, 1) do
    previous = Process.get(@read_override)
    Process.put(@read_override, read)

    try do
      fun.()
    after
      if previous, do: Process.put(@read_override, previous), else: Process.delete(@read_override)
    end
  end

  @doc false
  # The cached value for a row (or `nil`, a site with none). Never `nil`
  # itself — see `KilnCMS.OrgSettings`: a `nil` would not be cached.
  @spec build(struct() | nil) :: Settings.t()
  def build(nil), do: %Settings{}

  def build(row) do
    %Settings{
      block_ai_training: row.block_ai_training == true,
      block_ai_agents: row.block_ai_agents == true,
      rules:
        Enum.map(row.rules || [], fn rule ->
          %{
            user_agent: rule.user_agent,
            allow: rule.allow || [],
            disallow: rule.disallow || []
          }
        end)
    }
  end

  @doc """
  The tokens the site's presets disallow, in list order: the training tokens
  with `block_ai_training` or `block_ai_agents`, then the agent tokens with
  `block_ai_agents` (the second switch is "also block", so it implies the
  first).
  """
  @spec preset_tokens(Settings.t()) :: [String.t()]
  def preset_tokens(%Settings{} = settings) do
    training? = settings.block_ai_training or settings.block_ai_agents

    if(training?, do: BotClass.ai_training_tokens(), else: []) ++
      if settings.block_ai_agents, do: BotClass.ai_agent_tokens(), else: []
  end

  @doc """
  The file body for `settings` (or `:unavailable`, which renders as a site
  with no rules), followed by one `Sitemap:` line per URL in `sitemaps`.
  """
  @spec render(Settings.t() | :unavailable, [String.t()]) :: String.t()
  def render(:unavailable, sitemaps), do: render(%Settings{}, sitemaps)

  def render(%Settings{} = settings, sitemaps) when is_list(sitemaps) do
    {star, named} = settings.rules |> valid_rules() |> Enum.split_with(&(&1.user_agent == "*"))

    preset = preset_tokens(settings)
    preset_keys = MapSet.new(preset, &String.downcase/1)
    named_keys = MapSet.new(named, &String.downcase(&1.user_agent))

    preset_group =
      case Enum.reject(preset, &MapSet.member?(named_keys, String.downcase(&1))) do
        [] -> []
        tokens -> [{tokens, [], ["/"]}]
      end

    named_groups =
      Enum.map(named, fn rule ->
        disallow =
          if MapSet.member?(preset_keys, String.downcase(rule.user_agent)),
            do: Enum.uniq(rule.disallow ++ ["/"]),
            else: rule.disallow

        {[rule.user_agent], rule.allow, disallow}
      end)

    star_group =
      case star do
        [rule | _rest] -> {["*"], rule.allow, rule.disallow}
        [] -> {["*"], ["/"], []}
      end

    groups =
      Enum.map_join(preset_group ++ named_groups ++ [star_group], "\n", &group/1)

    sitemap_lines =
      sitemaps
      |> Enum.filter(&sitemap_url?/1)
      |> Enum.map_join(&"Sitemap: #{&1}\n")

    groups <> "\n" <> sitemap_lines
  end

  defp group({agents, allow, disallow}) do
    [
      Enum.map(agents, &"User-agent: #{&1}\n"),
      Enum.map(allow, &"Allow: #{&1}\n"),
      Enum.map(disallow, &"Disallow: #{&1}\n")
    ]
    |> IO.iodata_to_binary()
  end

  # The render-time re-check: unsafe tokens and paths dropped, a group left
  # with no paths dropped, and a second group for a token already named
  # dropped (the validation refuses both at write time). The `*` group may be
  # left empty: it renders as `Allow: /` then, never as nothing.
  defp valid_rules(rules) do
    rules
    |> Enum.filter(&user_agent?(&1.user_agent))
    |> Enum.map(fn rule ->
      %{
        rule
        | allow: rule.allow |> Enum.filter(&path?/1) |> Enum.take(@max_paths),
          disallow: rule.disallow |> Enum.filter(&path?/1) |> Enum.take(@max_paths)
      }
    end)
    |> Enum.reject(&(&1.allow == [] and &1.disallow == []))
    |> Enum.uniq_by(&String.downcase(&1.user_agent))
    |> Enum.take(@max_rules)
  end

  # The Sitemap URLs come from the deployment's own base URL, never from the
  # row; still one line, or nothing.
  defp sitemap_url?(url) when is_binary(url) do
    Regex.match?(~r/\A[\x21-\x7E]+\z/, url) and
      match?({:ok, %URI{scheme: s}} when s in ["https", "http"], URI.new(url))
  end

  defp sitemap_url?(_url), do: false

  # --- value rules (shared with `KilnCMS.CMS.Validations.RobotsTxt`) ---------

  @doc "A robots.txt product token, or `*`: one line, no `/`, at most 64 bytes."
  @spec user_agent?(term()) :: boolean()
  def user_agent?("*"), do: true

  def user_agent?(value) when is_binary(value),
    do: byte_size(value) <= @max_user_agent_bytes and Regex.match?(@user_agent, value)

  def user_agent?(_value), do: false

  @doc "A robots.txt path: starts with `/`, one line of printable ASCII, at most 200 bytes."
  @spec path?(term()) :: boolean()
  def path?(value) when is_binary(value),
    do: byte_size(value) <= @max_path_bytes and Regex.match?(@path, value)

  def path?(_value), do: false
end
