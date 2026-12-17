defmodule KilnCMS.Accounts.SignInVelocity do
  @moduledoc """
  The deployment-wide failed sign-in signal: how many **different** submitted
  addresses have a password sign-in that failed and has not since been
  resolved, per client network and across the whole installation.

  The per-account budget (`KilnCMS.Accounts.AccountThrottle`) and the
  human-verification gate's account and client-address axes
  (`KilnCMS.Challenge.Gate`) each count one key. This counts across keys:
  different submitted addresses, per network and for the installation.

  It is a signal, never a budget: nothing here refuses a sign-in. A network
  past `network_challenge` makes the gate ask for a challenge on the browser
  sign-in, and on the API sign-in while `api_sign_in` is on, where the gate
  applies (a usable provider). The installation past `instance_distinct` or `instance_failures`
  records `sign_in_velocity_exceeded` and raises the platform alert
  `sign_in_velocity` (`KilnCMS.Security.SignInVelocityAlert`), and puts the
  installation under pressure (`instance_pressure/0`, "Installation-wide
  pressure" below), which the gate reads for the browser sign-in as it reads
  a network's (never for the API sign-in). With no provider failures are
  counted and alerted on but not challenged, and so they are on the API
  sign-in while `api_sign_in` is off.

  ## What is counted

  Fed from `KilnCMS.Accounts.Preparations.ThrottleSignIn`'s
  `after_transaction` hook for a credential failure only (a wrong password or
  an unknown address, the failures the gate's address axis counts), whether or
  not a provider is configured. Every key is the submitted address's
  `AccountThrottle.digest/1` (so `Bob@` and `bob@` are one address) and the
  caller's network, never a resolved account: an address with no account is
  written exactly as one with an account, so none of this is an oracle for
  which addresses exist.

    * `failures` — every credential failure, a sharded tally.
    * `distinct` — the first failure for an address in a window claims it
      (`ThrottleStore.hit/5` with a limit of one) and adds one, so a hundred
      failures at one address count once.
    * per network — the same claim keyed on the network and the address, and
      a per-network count of the addresses it claimed. The network is the
      caller's `/24` (IPv4, a mapped address folded first) or `/56` (IPv6).
      Loopback, private, unique local and link-local addresses, the shared
      address space inside a carrier-grade NAT (`100.64.0.0/10`), and the
      operator's `TRUSTED_PROXIES` are never a network here: such an address
      is usually a proxy's, and one network would then be everyone. They
      still count towards the installation's totals. The public address a
      carrier-grade NAT presents is an ordinary address, and its `/24` is a
      network like any other.

  ## Resolved, never refunded

  A failure is resolved when the same address then signs in: the password
  verifies (the first factor of a two-step account included), a password
  reset completes, a passkey or the second factor lands. `release/2` then
  claims a second first-seen key for the address and adds one to a
  `released` count, per network and for the installation; readers subtract
  it. Nothing is ever decremented, so concurrent releases cannot double up
  (the claim admits one) and nothing reads, then forgets. A release counts
  only for an address that has a failure claimed in the same window (and, per
  network, from that network), so signing in to accounts that never failed
  cannot hide failures on others.

  So forty people behind one office NAT who each mistype once and then get it
  right leave that network at zero.

  ## Windows and thresholds

  Fixed windows by the database clock, as every `ThrottleStore` counter.
  `config :kiln_cms, KilnCMS.Accounts.SignInVelocity`:

    * `window` — 15 minutes;
    * `network_challenge` — 10 unresolved addresses from one network;
    * `instance_distinct` — 50 unresolved addresses across the installation;
    * `instance_failures` — 500 credential failures across the installation;
    * `alert_window` — an hour: at most one `sign_in_velocity` alert in it
      (`KilnCMS.Security.SignInVelocityAlert.alert_window/0`, never shorter
      than `window`);
    * `instance_challenge` — `true`: whether installation-wide pressure is
      read at all. `false` keeps the event and the alert and challenges no
      sign-in for it. `KILN_SIGN_IN_INSTANCE_CHALLENGE` sets it at runtime;
    * `cache_ms` — 5 seconds: how long a node keeps its reading of
      installation-wide pressure (`0` reads it every time, as the tests do).

  `enabled: false` turns the counting off; it is the test suite's default
  (`config/test.exs`) and only a test seam, for the reason
  `KilnCMS.Security.Alerts.enabled?/0` gives: the installation-wide rows are
  shared by every sandboxed test that fails a sign-in, and each would wait
  on another's uncommitted row. A test about this turns it on, in an
  `async: false` module.

  When the database cannot answer, `ThrottleStore` counts on this node, as it
  does for every budget; a read that cannot answer reads as no pressure.

  ## Installation-wide pressure

  `instance_pressure/0` is `:challenge` while the current window **or the
  one before it** is over the alert's own condition (`instance_over?/3`,
  which `SignInVelocityAlert` uses too, so the two cannot drift). Reading the
  previous window is the hysteresis, with no state stored anywhere: the
  current window's counts start from zero at every boundary, and without it
  pressure would drop at each one. Once on, it ends at the start of the
  second window after the last one over the threshold, so only after a whole
  window below it.

  The previous window's rows outlive it by `ThrottleStore.count_grace/0` (an
  hour). With a `window` longer than that they may be gone partway through
  the next window, so only the current window is read: a long window resets
  rarely, and pressure then ends with the window it was over in.

  Each node keeps its reading for `cache_ms` (`KilnCMS.Accounts.SignInVelocity.Cache`):
  one read (`ThrottleStore.recent_window_sums/3`) per node per `cache_ms`,
  made by one caller while every other uses the previous answer. A crossing
  the alert sees on this node switches it on at once (`arm_instance_pressure/0`).
  A read that cannot answer is no pressure, the direction that cannot lock
  anyone out.

  ## Telemetry

  `[:kiln_cms, :sign_in, :velocity]`, measurement `count: 1`, with metadata
  `event`: `:failure` (plus `first_seen`, whether it claimed a new address,
  and `network`, `:counted` or `:skipped`), `:release`, `:network_pressure`
  (a sign-in attempt the gate asked for a challenge because of its network,
  from `KilnCMS.Challenge.Gate.sign_in_reserving/3`), `:instance_pressure`
  (the same, because of installation-wide pressure), `:known_device` (plus
  `axis`, `:network` or `:instance`: a known-device cookie lifted that
  pressure for the address typed), `:threshold`
  (plus `reason`, `:distinct` or `:failures`, on the call that tripped the
  alert on this node) and `:instance_pressure_state` (plus `state`, `:on` or
  `:off`, when this node's reading of installation-wide pressure changes).
  """

  import Bitwise

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.Accounts.SignInVelocity.Cache
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Repo
  alias KilnCMS.Security.Cidr
  alias KilnCMS.Security.Recorder

  @seen "velocity:seen"
  @distinct "velocity:distinct"
  @failures "velocity:failures"
  @released "velocity:released"
  @released_distinct "velocity:released_distinct"
  @net_seen "velocity:net_seen"
  @net_distinct "velocity:net_distinct"
  @net_released "velocity:net_released"
  @net_released_distinct "velocity:net_released_distinct"

  @buckets [
    @seen,
    @distinct,
    @failures,
    @released,
    @released_distinct,
    @net_seen,
    @net_distinct,
    @net_released,
    @net_released_distinct,
    # The alert's once-per-window claim, `SignInVelocityAlert.claim_bucket/0`.
    "velocity:alerted"
  ]

  # The installation's tallies are spread over this many rows, so concurrent
  # failures do not queue on one row lock (`ThrottleStore.count_sharded/5`).
  @shards 16
  @instance "instance"

  # A count that is never a gate: `hit/5` admits up to it and only the count
  # is read.
  @count_only 1_000_000_000

  @defaults [
    window: :timer.minutes(15),
    network_challenge: 10,
    instance_distinct: 50,
    instance_failures: 500,
    alert_window: :timer.hours(1),
    instance_challenge: true,
    cache_ms: :timer.seconds(5)
  ]

  @typedoc "What the installation's totals were after a counted failure."
  @type tally :: %{
          failures: non_neg_integer(),
          distinct: non_neg_integer() | nil,
          window_index: integer(),
          source: :shared | :local
        }

  @doc "Every `ThrottleStore` bucket this module writes, for a test or a demo reset to clear."
  @spec buckets() :: [String.t()]
  def buckets, do: @buckets

  @doc "Whether failures are counted (see the moduledoc on `enabled: false`)."
  @spec enabled?() :: boolean()
  def enabled?, do: Keyword.get(settings(), :enabled, true) != false

  @doc """
  A threshold or the window, from `config :kiln_cms, KilnCMS.Accounts.SignInVelocity`
  over the defaults in the moduledoc.
  """
  @spec threshold(
          :window
          | :network_challenge
          | :instance_distinct
          | :instance_failures
          | :alert_window
        ) :: pos_integer()
  def threshold(name)
      when name in [
             :window,
             :network_challenge,
             :instance_distinct,
             :instance_failures,
             :alert_window
           ] do
    case Keyword.get(settings(), name) do
      value when is_integer(value) and value > 0 -> value
      _unset -> Keyword.fetch!(@defaults, name)
    end
  end

  @doc """
  Whether installation-wide pressure is read at all (`instance_challenge`,
  default `true`). Only an explicit `false` turns it off.
  """
  @spec instance_challenge?() :: boolean()
  def instance_challenge?, do: Keyword.get(settings(), :instance_challenge, true) != false

  @doc """
  How long this node keeps its reading of installation-wide pressure, in ms
  (`cache_ms`, default 5 seconds; `0` reads every time).
  """
  @spec cache_ms() :: non_neg_integer()
  def cache_ms do
    case Keyword.get(settings(), :cache_ms) do
      value when is_integer(value) and value >= 0 -> value
      _unset -> Keyword.fetch!(@defaults, :cache_ms)
    end
  end

  @doc "The shipped thresholds, with no configuration applied."
  @spec defaults() :: keyword()
  def defaults, do: @defaults

  @doc """
  Counts one credential failure on `identifier` (as submitted) from the
  client address in the action `context`. Returns the installation's totals
  (`nil` when off), which the caller hands to
  `KilnCMS.Security.SignInVelocityAlert.check/1`.

  Never inside a transaction (`ThrottleStore.hit/5` raises there).
  """
  @spec record_failure(map(), String.t() | nil) :: tally() | nil
  def record_failure(context, identifier) do
    if enabled?() do
      digest = AccountThrottle.digest(identifier || "")
      window = threshold(:window)
      first? = claim(@seen, digest, window)
      network = network(context)

      {failures, window_index, source} =
        ThrottleStore.count_sharded(@failures, @instance, window, @shards, shard: shard(digest))

      distinct =
        if first? do
          {total, _index, _source} =
            ThrottleStore.count_sharded(@distinct, @instance, window, @shards,
              shard: shard(digest)
            )

          total
        end

      if network && claim(@net_seen, net_key(network, digest), window),
        do: ThrottleStore.hit(@net_distinct, network, window, @count_only)

      emit(%{
        event: :failure,
        first_seen: first?,
        network: if(network, do: :counted, else: :skipped)
      })

      %{failures: failures, distinct: distinct, window_index: window_index, source: source}
    end
  end

  @doc """
  Resolves `identifier`'s failure in this window: it has now signed in. `ip`
  is the client address it signed in from (text), or `nil` when the caller has
  none; the network is resolved only when the failure came from the same
  network. Once per address per window (see "Resolved, never refunded").

  Best-effort: `:ok` whatever happens, and nothing at all inside a
  transaction, where `ThrottleStore.hit/5` cannot run.
  """
  @spec release(String.t() | nil, String.t() | nil) :: :ok
  def release(nil, _ip), do: :ok

  def release(identifier, ip) do
    if enabled?() and not Repo.in_transaction?() do
      digest = AccountThrottle.digest(identifier)
      window = threshold(:window)

      if seen?(@seen, digest, window) and claim(@released, digest, window) do
        ThrottleStore.count_sharded(@released_distinct, @instance, window, @shards,
          shard: shard(digest)
        )

        emit(%{event: :release})
      end

      release_network(network_of(ip), digest, window)
    end

    :ok
  end

  defp release_network(nil, _digest, _window), do: :ok

  defp release_network(network, digest, window) do
    key = net_key(network, digest)

    if seen?(@net_seen, key, window) and claim(@net_released, key, window),
      do: ThrottleStore.hit(@net_released_distinct, network, window, @count_only)

    :ok
  end

  @doc """
  Whether the client network in the action `context` has enough unresolved
  failed sign-ins (`network_challenge`) that the gate should ask for a
  challenge. `:none` when off, for an address that is not counted as a
  network (see the moduledoc), or when nothing can be read. Charges nothing.
  """
  @spec network_pressure(map()) :: :none | :challenge
  def network_pressure(context) do
    with true <- enabled?(),
         network when is_binary(network) <- network(context) do
      window = threshold(:window)

      unresolved =
        ThrottleStore.peek(@net_distinct, network, window) -
          ThrottleStore.peek(@net_released_distinct, network, window)

      if unresolved >= threshold(:network_challenge), do: :challenge, else: :none
    else
      _none -> :none
    end
  end

  @doc """
  The installation's unresolved addresses in window `window_index`: the
  `distinct` total less what was resolved. A resolved count that cannot be
  read counts as none resolved: the direction that still alerts.
  """
  @spec unresolved(non_neg_integer(), integer()) :: non_neg_integer()
  def unresolved(distinct, window_index) do
    released =
      ThrottleStore.window_sum(
        @released_distinct,
        ThrottleStore.sharded_keys(@instance, @shards),
        window_index
      ) || 0

    max(distinct - released, 0)
  end

  @doc """
  The alert's condition on one window's installation totals: `distinct`
  addresses that failed less the `released` ones that have since signed in
  at `instance_distinct` or more, or `failures` at `instance_failures` or
  more. `instance_crossed/3` says which.
  """
  @spec instance_over?(non_neg_integer(), non_neg_integer(), non_neg_integer()) :: boolean()
  def instance_over?(failures, distinct, released),
    do: instance_crossed(failures, distinct, released) != nil

  @doc """
  Which threshold `instance_over?/3` is over: `:distinct` (checked first),
  `:failures`, or `nil`.
  """
  @spec instance_crossed(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          :distinct | :failures | nil
  def instance_crossed(failures, distinct, released)
      when is_integer(failures) and is_integer(distinct) and is_integer(released) do
    cond do
      distinct - released >= threshold(:instance_distinct) -> :distinct
      failures >= threshold(:instance_failures) -> :failures
      true -> nil
    end
  end

  @doc """
  Whether the installation is under pressure: `:challenge` while the current
  or the previous window is over `instance_over?/3` (see "Installation-wide
  pressure"). `:none` when off, when `instance_challenge` is false, or when
  nothing can be read. Charges nothing; cached per node for `cache_ms`.

  The human-verification gate asks for a challenge on the browser sign-in
  while this is `:challenge`, where it applies at all.
  """
  @spec instance_pressure() :: :none | :challenge
  def instance_pressure do
    if enabled?() and instance_challenge?() and cached_instance_pressure(),
      do: :challenge,
      else: :none
  end

  @doc """
  Switches this node's reading of installation-wide pressure on now, fresh
  for `cache_ms`: `KilnCMS.Security.SignInVelocityAlert` calls it on a
  crossing it saw, so this node challenges from the next sign-in rather than
  from its next read. Nothing while the signal is off or `instance_challenge`
  is false, so this node never says it switched on with nothing to switch it
  off again.
  """
  @spec arm_instance_pressure() :: :ok
  def arm_instance_pressure do
    if enabled?() and instance_challenge?() and not Cache.arm(cache_ms()),
      do: emit(%{event: :instance_pressure_state, state: :on})

    :ok
  end

  @doc false
  # Test seam: forget this node's reading, as at boot.
  @spec reset_cache() :: :ok
  def reset_cache, do: Cache.reset()

  defp cached_instance_pressure do
    case Cache.claim(cache_ms()) do
      :cached -> Cache.on?()
      {:refresh, claimed} -> store_instance_pressure(read_instance_pressure(), claimed)
      :uncached -> read_instance_pressure()
    end
  end

  # An `arm_instance_pressure/0` while this read ran is fresher than it: the
  # read is then not stored, and the armed answer stands.
  defp store_instance_pressure(on?, claimed) do
    case Cache.store(on?, claimed) do
      {:stored, previous} when previous != on? ->
        emit(%{event: :instance_pressure_state, state: if(on?, do: :on, else: :off)})
        on?

      {:stored, _unchanged} ->
        on?

      :superseded ->
        Cache.on?()
    end
  end

  defp read_instance_pressure do
    window = threshold(:window)

    case ThrottleStore.recent_window_sums(
           [@failures, @distinct, @released_distinct],
           ThrottleStore.sharded_keys(@instance, @shards),
           window
         ) do
      {:ok, %{window_index: current, sums: sums}} ->
        # The previous window only while its rows are sure to be there.
        windows =
          if window <= ThrottleStore.count_grace(), do: [current, current - 1], else: [current]

        Enum.any?(windows, &window_over?(sums, &1))

      :unavailable ->
        false
    end
  end

  defp window_over?(sums, index) do
    instance_over?(
      Map.get(sums, {@failures, index}, 0),
      Map.get(sums, {@distinct, index}, 0),
      Map.get(sums, {@released_distinct, index}, 0)
    )
  end

  @doc false
  # Telemetry for a decision made elsewhere on this signal.
  @spec emit(map()) :: :ok
  def emit(metadata) do
    :telemetry.execute([:kiln_cms, :sign_in, :velocity], %{count: 1}, metadata)
  end

  @doc """
  The network the client address in `context` is counted under, or `nil`
  (no address, or one that is never a network here; see the moduledoc).
  """
  @spec network(map()) :: String.t() | nil
  def network(context), do: context |> client_ip() |> network_of()

  @doc """
  The client address an action `context` carries (text), as every sign-in
  door records it (`KilnCMS.Security.AuthEvents`), or `nil`.
  """
  @spec client_ip(map() | nil) :: String.t() | nil
  def client_ip(context) when is_map(context) do
    case get_in(context, [Recorder.context_key(), :ip]) do
      ip when is_binary(ip) and ip != "" -> ip
      _none -> nil
    end
  end

  def client_ip(_context), do: nil

  defp network_of(ip) when is_binary(ip) do
    with {:ok, tuple} <- :inet.parse_strict_address(String.to_charlist(String.trim(ip))),
         true <- Cidr.public_unicast?(tuple),
         false <- trusted_proxy?(tuple) do
      network_range(tuple)
    else
      _not_a_network -> nil
    end
  end

  defp network_of(_ip), do: nil

  # An IPv6 network is the address's `/56`; IPv4 (a mapped address folded
  # first) is its `/24`.
  defp network_range(tuple) do
    case Cidr.parse(Cidr.client_range(tuple)) do
      {:ok, {:inet6, net, _prefix}} -> Cidr.format({:inet6, (net >>> 72) <<< 72, 56})
      _ipv4 -> Cidr.truncate(tuple)
    end
  end

  defp trusted_proxy?(ip) do
    :kiln_cms
    |> Application.get_env(:trusted_proxies, [])
    |> Enum.any?(&Cidr.contains?(to_string(&1), ip))
  end

  # The first call for `key` in this window, of all calls on every node.
  defp claim(bucket, key, window), do: ThrottleStore.hit(bucket, key, window, 1) == {:allow, 1}

  defp seen?(bucket, key, window), do: ThrottleStore.peek(bucket, key, window) > 0

  defp net_key(network, digest), do: network <> "|" <> digest

  # The shard an address's tallies go to: from the key's HMAC, so it is spread
  # evenly and cannot be steered by choosing the address.
  defp shard(digest) do
    <<n::unsigned-32, _rest::binary>> = ThrottleStore.key_hash(digest)
    rem(n, @shards)
  end

  defp settings, do: Application.get_env(:kiln_cms, __MODULE__, [])
end
