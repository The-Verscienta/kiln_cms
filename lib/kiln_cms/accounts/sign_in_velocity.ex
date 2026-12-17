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
  sign-in, where the gate applies (a usable provider); the API sign-in never
  reads it. The installation past `instance_distinct` or `instance_failures`
  records `sign_in_velocity_exceeded` and raises the platform alert
  `sign_in_velocity` (`KilnCMS.Security.SignInVelocityAlert`). With no
  provider, and on the API sign-in, failures are counted and alerted on but
  not challenged.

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
      than `window`).

  `enabled: false` turns the counting off; it is the test suite's default
  (`config/test.exs`) and only a test seam, for the reason
  `KilnCMS.Security.Alerts.enabled?/0` gives: the installation-wide rows are
  shared by every sandboxed test that fails a sign-in, and each would wait
  on another's uncommitted row. A test about this turns it on, in an
  `async: false` module.

  When the database cannot answer, `ThrottleStore` counts on this node, as it
  does for every budget; a read that cannot answer reads as no pressure.

  ## Telemetry

  `[:kiln_cms, :sign_in, :velocity]`, measurement `count: 1`, with metadata
  `event`: `:failure` (plus `first_seen`, whether it claimed a new address,
  and `network`, `:counted` or `:skipped`), `:release`, `:network_pressure`
  (a sign-in attempt the gate asked for a challenge because of its network,
  from `KilnCMS.Challenge.Gate.sign_in_reserving/3`) and `:threshold`
  (plus `reason`, `:distinct` or `:failures`, on the call that tripped the
  alert on this node).
  """

  import Bitwise

  alias KilnCMS.Accounts.AccountThrottle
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
    alert_window: :timer.hours(1)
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
