defmodule KilnCMS.Security.IpBlocklist do
  @moduledoc """
  Is this address blocked for this site? (#2242) — the matcher behind
  `KilnCMSWeb.Plugs.IpBlock` and the socket checks.

  ## The hot path

  `blocked?/2` runs on every dynamic request, so it is built to cost nothing when
  nothing is blocked:

    * loopback is answered `false` before anything else (and never matched);
    * a site's rules are read once and kept, parsed, in a cache of their own
      (`#{inspect(__MODULE__)}`, the shape of `KilnCMS.Cache.Hosts`, so a content
      bust cannot empty it and a flood of tenants cannot evict published pages),
      for a short named TTL (`ttl/0`);
    * a site with no rules caches an empty list and short-circuits on it;
    * expiry is judged at match time against the cached `expires_at`, so a rule
      stops matching on the second it lapses, not on the next refill.

  A rule written or removed through the resource busts the entry on every node
  (`bust/1`, via `KilnCMS.AfterCommit` and `KilnCMS.Cache.ClusterBust`). A row
  removed by hand in SQL (the documented recovery path) is picked up when the TTL
  runs out, which is why the TTL is a minute and not five.

  A fill that read the rules before a write committed, and stores after that
  write's bust, would put the old list back for the TTL. Fills and busts go
  through `KilnCMS.Cache.FillGuard`, which discards such a fill (#2972): the
  request that ran it is answered from what it read, and nothing is stored.

  ## It fails open

  The list is read as `KilnCMS.SystemActor.new(:ip_block)` with
  `authorize_with: :error`: a refused read would otherwise come back as `{:ok,
  []}` and be cached as "no rules". Any failed read — database down, grant lost —
  lets the request through, logs a warning that carries no address, and is **never
  cached**, so the next request tries again. A block list that took the site down
  with the database would be worse than the abuse it answers.

  Callers are request edges, never a transaction: the fill is a plain read.
  """

  import Cachex.Spec, only: [hook: 1]

  alias KilnCMS.Cache.ClusterBust
  alias KilnCMS.Cache.FillGuard
  alias KilnCMS.CMS
  alias KilnCMS.Security.Cidr

  require Logger

  @cache :kiln_cms_ip_blocklist_cache
  @max_entries 5_000
  @ttl :timer.minutes(1)

  @doc "The cache's registered name, for tests and observability."
  def cache_name, do: @cache

  @doc "How long a site's compiled rules are trusted without a bust, in milliseconds."
  def ttl, do: @ttl

  @doc false
  def child_spec(_arg) do
    # `transactions: true`: `KilnCMS.Cache.FillGuard` orders fills and busts
    # by transaction.
    Supervisor.child_spec(
      {Cachex,
       name: @cache,
       transactions: true,
       hooks: [hook(module: Cachex.Limit.Evented, args: {@max_entries, [reclaim: 0.1]})]},
      id: __MODULE__
    )
  end

  @doc """
  Is `ip` (an address tuple) blocked for `org` (an organization or its id)?

  `false` for anything that is not an address, for loopback, and whenever the
  rules cannot be read. A plain question with no side effect: the scanner
  guard asks it too, and its asking is not a refused request. The request
  edges use `match/2`.
  """
  @spec blocked?(struct() | Ash.UUID.t() | nil, term()) :: boolean()
  def blocked?(org, ip), do: match(org, ip) != false

  @doc """
  The rule that blocks `ip` for `org`: `{:blocked, rule, source}` with the
  matching rule's canonical text (`KilnCMS.Security.Cidr.format/1`) and who
  added it (`KilnCMS.CMS.IpBlockRule`'s `source`), or `false` on the same
  terms as `blocked?/2`.

  When several active rules contain `ip`, an `:admin` rule wins over a
  `:scanner_guard` one (#2810): a temporary rule the scanner guard added
  inside a range an admin blocked must not hide the admin's rule, whose
  refusals raise the `blocked_ip` alert. Among rules of one source, the
  first in list order (newest first).
  """
  @spec match(struct() | Ash.UUID.t() | nil, term()) ::
          {:blocked, String.t(), :admin | :scanner_guard} | false
  def match(%{id: org_id}, ip), do: match(org_id, ip)
  def match(nil, _ip), do: false

  def match(org_id, ip) when is_binary(org_id) and is_tuple(ip) do
    if Cidr.loopback?(ip) do
      false
    else
      case rules(org_id) do
        [] -> false
        rules -> first_match(rules, ip, DateTime.utc_now())
      end
    end
  end

  def match(_org, _ip), do: false

  # The first active `:admin` rule containing `ip` ends the search; a
  # `:scanner_guard` one is kept only until an admin rule turns up.
  defp first_match(rules, ip, now) do
    Enum.reduce_while(rules, false, fn {cidr, expires_at, source}, found ->
      cond do
        not active?(expires_at, now) or not Cidr.contains?(cidr, ip) -> {:cont, found}
        source == :admin -> {:halt, {:blocked, Cidr.format(cidr), :admin}}
        found == false -> {:cont, {:blocked, Cidr.format(cidr), source}}
        true -> {:cont, found}
      end
    end)
  end

  defp active?(expires_at, now),
    do: is_nil(expires_at) or DateTime.compare(expires_at, now) == :gt

  @doc """
  Would a rule for `cidr` (text) block `client_ip`? The self-lockout check.

  `true` when `client_ip` is `nil`: an unknown address cannot be shown to be
  outside the rule. An unparseable `cidr` blocks nothing (the write is refused on
  its own account).
  """
  @spec would_block?(term(), :inet.ip_address() | nil) :: boolean()
  def would_block?(cidr, client_ip) do
    case Cidr.parse(cidr) do
      {:ok, parsed} -> is_nil(client_ip) or Cidr.contains?(parsed, client_ip)
      _invalid -> false
    end
  end

  @doc "Forget a site's cached rules, on this node and every other."
  @spec bust(Ash.UUID.t()) :: :ok
  def bust(org_id), do: ClusterBust.broadcast_in(@cache, [key(org_id)])

  @doc "Drop every cached entry on this node. For tests."
  @spec clear() :: :ok
  def clear do
    _cleared = FillGuard.clear(@cache)
    :ok
  end

  defp key(org_id), do: "rules:#{org_id}"

  # The parsed, still-unexpired-or-not rules for a site. `[]` on a failed read,
  # which is not stored.
  defp rules(org_id) do
    if enabled?() do
      case Cachex.get(@cache, key(org_id)) do
        {:ok, rules} when is_list(rules) -> rules
        _miss_or_cache_down -> fill(org_id)
      end
    else
      load(org_id) |> elem(1)
    end
  end

  # `began` is taken before the read, so a bust that lands while it runs keeps
  # its answer out of the cache (`KilnCMS.Cache.FillGuard`).
  defp fill(org_id) do
    began = FillGuard.begin()

    case load(org_id) do
      {:ok, rules} ->
        FillGuard.put(@cache, key(org_id), rules, [expire: @ttl], began)
        rules

      {:error, rules} ->
        rules
    end
  end

  defp load(org_id) do
    actor = KilnCMS.SystemActor.resolve(:ip_block)

    case CMS.list_ip_block_rules(actor: actor, tenant: org_id, authorize_with: :error) do
      {:ok, records} ->
        {:ok, compile(records)}

      {:error, _error} ->
        # No address, no org, no error body: the log carries the fact only.
        Logger.warning("IpBlocklist: could not read the block rules; failing open")
        {:error, []}
    end
  end

  # `{parsed, expires_at, source}`. The cache is node-local and starts empty,
  # so a node never reads an entry compiled to an older shape.
  defp compile(records) do
    for %{cidr: text, expires_at: expires_at, source: source} <- records,
        {:ok, parsed} <- [Cidr.parse(text)],
        do: {parsed, expires_at, source}
  end

  defp enabled? do
    :kiln_cms |> Application.get_env(KilnCMS.Cache, []) |> Keyword.get(:enabled, true)
  end
end
