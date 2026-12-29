defmodule KilnCMS.Security.Cidr do
  @moduledoc """
  Pure IP/CIDR parsing, normalisation and matching, shared by the operator's
  block list (#2242) and the admin allowlist (#2248). No I/O, no config: the
  same input always gives the same answer, so the matcher and the write-time
  validation cannot disagree.

  A CIDR is the parsed triple `{family, network, prefix}` — `family` is `:inet`
  or `:inet6`, `network` the address as an integer with the host bits already
  cleared, `prefix` the mask length. A bare address is a single-host rule
  (`/32` or `/128`).

  ## Normalisation

  `normalise/1` gives one stored spelling per range, so the unique identity on
  the resource and a `contains?/2` comparison both see the same rule however an
  operator typed it:

    * host bits are masked off (`10.1.2.3/8` is `10.0.0.0/8`)
    * IPv6 is lowercase and compressed (`:inet.ntoa/1`)
    * an IPv4-mapped IPv6 range (`::ffff:10.0.0.0/104`) is stored as the IPv4
      range it means (`10.0.0.0/8`) — a client behind a dual-stack listener
      shows up as the mapped form, and a rule must catch it either way

  ## What may be blocked

  `blockable/1` is the write-time guard. It refuses what would lock an operator
  out of their own host or, in one keystroke, everyone out of the site:

    * anything that overlaps loopback (`127.0.0.0/8`, `::1`): the health probes
      and local tooling arrive from there, and it is never matched either
      (`loopback?/1`)
    * IPv4 wider than `/8`, IPv6 wider than `/16` (so `0.0.0.0/0` and
      `::/0` are refused)

  Parsing is strict: no leading-zero octets (`010.0.0.1` is read as octal by
  some stacks and decimal by others), no IPv6 zone ids, no whitespace inside.
  """

  import Bitwise

  @type family :: :inet | :inet6
  @type t :: {family(), non_neg_integer(), non_neg_integer()}
  @type ip :: :inet.ip_address()

  @min_prefix %{inet: 8, inet6: 16}
  @bits %{inet: 32, inet6: 128}
  # The network an address or range is shown as (`truncate/1`, `truncate_range/1`).
  @display_prefix %{inet: 24, inet6: 48}
  # The network a sighting's cap groups a client by (`network_block/1`, #3504):
  # wider than `@display_prefix`, so one spoofer's whole `/16` is one network.
  @network_prefix %{inet: 16, inet6: 48}

  # ::ffff:0:0/96 as a network integer.
  @mapped_net 0xFFFF <<< 32

  @doc "Shortest allowed prefix per family (the floor `blockable/1` enforces)."
  @spec min_prefix(family()) :: non_neg_integer()
  def min_prefix(family), do: Map.fetch!(@min_prefix, family)

  @doc """
  Parses `input` (an address, or `address/prefix`) into a masked, canonical
  `t:t/0`.

      iex> KilnCMS.Security.Cidr.parse("10.1.2.3/8")
      {:ok, {:inet, 167_772_160, 8}}

      iex> KilnCMS.Security.Cidr.parse("not an ip")
      {:error, :invalid}
  """
  @spec parse(term()) :: {:ok, t()} | {:error, :invalid}
  def parse(input) when is_binary(input) do
    with [addr | rest] when length(rest) <= 1 <- String.split(String.trim(input), "/"),
         {:ok, ip} <- read_address(addr),
         {family, int} = to_int(ip),
         {:ok, prefix} <- parse_prefix(rest, @bits[family]) do
      {:ok, canonical({family, int, prefix})}
    else
      _ -> {:error, :invalid}
    end
  end

  def parse(_), do: {:error, :invalid}

  @doc """
  Parses one address, strictly: no prefix, no zone (`%eth0`), no short or
  leading-zero IPv4. An IPv4-mapped IPv6 address comes back as the IPv4 address
  it carries.

      iex> KilnCMS.Security.Cidr.parse_address("::ffff:203.0.113.7")
      {:ok, {203, 0, 113, 7}}

      iex> KilnCMS.Security.Cidr.parse_address("203.0.113.7/32")
      :error
  """
  @spec parse_address(String.t()) :: {:ok, ip()} | :error
  def parse_address(text) when is_binary(text) do
    case read_address(text) do
      {:ok, {0, 0, 0, 0, 0, 0xFFFF, hi, lo}} -> {:ok, from_int(:inet, hi <<< 16 ||| lo)}
      {:ok, ip} -> {:ok, ip}
      _not_an_address -> :error
    end
  end

  @doc """
  The stored spelling of `input`: masked, compressed, mapped ranges folded to
  IPv4. The prefix is always written, so `10.0.0.1` is `10.0.0.1/32`.

      iex> KilnCMS.Security.Cidr.normalise("::FFFF:10.0.0.1")
      {:ok, "10.0.0.1/32"}
  """
  @spec normalise(term()) :: {:ok, String.t()} | {:error, :invalid}
  def normalise(input) do
    with {:ok, cidr} <- parse(input), do: {:ok, format(cidr)}
  end

  @doc "The canonical text of a parsed CIDR."
  @spec format(t()) :: String.t()
  def format({family, net, prefix}) do
    :inet.ntoa(from_int(family, net)) |> List.to_string() |> Kernel.<>("/#{prefix}")
  end

  @doc """
  Is `ip` inside `cidr`? `cidr` is a string or a parsed `t:t/0`; `ip` an address
  tuple or string. An IPv4-mapped IPv6 address is tested as the IPv4 address it
  carries (and, for a rule written wider than the mapped block, as IPv6 too).
  Anything unparseable matches nothing.

      iex> KilnCMS.Security.Cidr.contains?("10.0.0.0/8", {0, 0, 0, 0, 0, 0xFFFF, 0x0A01, 0x0203})
      true

      iex> KilnCMS.Security.Cidr.contains?("10.0.0.0/8", {11, 0, 0, 1})
      false
  """
  @spec contains?(String.t() | t(), ip() | String.t()) :: boolean()
  def contains?(cidr, ip) when is_binary(cidr) do
    case parse(cidr) do
      {:ok, parsed} -> contains?(parsed, ip)
      _ -> false
    end
  end

  def contains?(cidr, ip) when is_binary(ip) do
    case read_address(String.trim(ip)) do
      {:ok, tuple} -> contains?(cidr, tuple)
      _ -> false
    end
  end

  def contains?({_, _, _} = cidr, ip) when is_tuple(ip) do
    case address_forms(ip) do
      [] -> false
      forms -> Enum.any?(forms, &within?(cidr, &1))
    end
  end

  def contains?(_cidr, _ip), do: false

  @doc """
  Does `outer` hold every address of `inner`? Both are ranges, as strings or
  parsed. Same family only: a stored range is canonical (an IPv4-mapped range
  is stored as IPv4), so an IPv6 range is never counted as covering an IPv4
  one, which errs towards "not covered". Anything unparseable covers nothing
  and is covered by nothing.

      iex> KilnCMS.Security.Cidr.covers?("10.0.0.0/8", "10.1.0.0/16")
      true

      iex> KilnCMS.Security.Cidr.covers?("10.1.0.0/16", "10.0.0.0/8")
      false
  """
  @spec covers?(String.t() | t(), String.t() | t()) :: boolean()
  def covers?(outer, inner) when is_binary(outer) or is_binary(inner) do
    with {:ok, outer} <- parsed(outer), {:ok, inner} <- parsed(inner) do
      covers?(outer, inner)
    else
      _invalid -> false
    end
  end

  def covers?({fam, _, outer_prefix} = outer, {fam, net, inner_prefix})
      when outer_prefix <= inner_prefix,
      do: within?(outer, {fam, net})

  def covers?(_outer, _inner), do: false

  @doc """
  Do the ranges `outers`, taken together, hold every address of `inner`?
  `covers?/2` asks one range at a time; this also counts ranges that only
  cover `inner` between them, whether they sit side by side or overlap
  (#3941). Same family only, for `covers?/2`'s reason. An unparseable entry of
  `outers` covers nothing, and an unparseable `inner` is covered by nothing.

      iex> KilnCMS.Security.Cidr.union_covers?(["10.1.0.0/17", "10.1.128.0/17"], "10.1.0.0/16")
      true

      iex> KilnCMS.Security.Cidr.union_covers?(["10.1.0.0/17", "10.1.192.0/18"], "10.1.0.0/16")
      false
  """
  @spec union_covers?([String.t() | t()], String.t() | t()) :: boolean()
  def union_covers?(outers, inner) when is_list(outers) do
    case parsed(inner) do
      {:ok, {family, _, _} = inner} ->
        {first, last} = bounds(inner)

        outers
        |> Enum.flat_map(&bounds_in(&1, family))
        |> Enum.sort()
        |> reaches?(first, last)

      {:error, :invalid} ->
        false
    end
  end

  defp bounds_in(cidr, family) do
    case parsed(cidr) do
      {:ok, {^family, _, _} = cidr} -> [bounds(cidr)]
      _other_family_or_invalid -> []
    end
  end

  # Walks the sorted ranges, moving `next` (the first address not yet covered)
  # past each one that starts at or before it. A range that starts later leaves
  # a gap, and so do all the ones after it.
  defp reaches?(_ranges, next, last) when next > last, do: true

  defp reaches?([{from, to} | rest], next, last) when from <= next,
    do: reaches?(rest, max(next, to + 1), last)

  defp reaches?(_gap_or_none, _next, _last), do: false

  defp bounds({family, net, prefix}), do: {net, net + (1 <<< (@bits[family] - prefix)) - 1}

  defp parsed({_, _, _} = cidr), do: {:ok, cidr}
  defp parsed(text), do: parse(text)

  @doc """
  Is the address loopback (`127.0.0.0/8`, `::1`, or the mapped form of either)?
  Loopback is never blocked, so a rule list can never cut off the node itself.
  """
  @spec loopback?(ip() | String.t()) :: boolean()
  def loopback?(ip) when is_binary(ip) do
    case read_address(String.trim(ip)) do
      {:ok, tuple} -> loopback?(tuple)
      _ -> false
    end
  end

  def loopback?(ip) when is_tuple(ip) do
    ip |> address_forms() |> Enum.any?(&loopback_form?/1)
  end

  def loopback?(_), do: false

  @doc """
  Write-time guard: may this rule be stored? `{:ok, cidr_string}` is the
  normalised rule; otherwise a reason — `:invalid`, `:too_broad` (below the
  prefix floor) or `:loopback` (overlaps `127.0.0.0/8` / `::1`).

      iex> KilnCMS.Security.Cidr.blockable("0.0.0.0/0")
      {:error, :too_broad}

      iex> KilnCMS.Security.Cidr.blockable("127.0.0.1")
      {:error, :loopback}
  """
  @spec blockable(term()) :: {:ok, String.t()} | {:error, :invalid | :too_broad | :loopback}
  def blockable(input) do
    with {:ok, {family, _, prefix} = cidr} <- parse(input),
         :ok <- check_floor(family, prefix),
         :ok <- check_loopback(cidr) do
      {:ok, format(cidr)}
    end
  end

  @doc """
  Write-time guard for an admin allowlist entry (#2248): the same rule as
  `blockable/1`. A range wider than the floor would admit a large part of the
  internet and defeat the list; loopback would admit everyone behind a
  same-host proxy that `TRUSTED_PROXIES` does not name, where every request
  arrives from `127.0.0.1`.

      iex> KilnCMS.Security.Cidr.allowable("198.51.100.7")
      {:ok, "198.51.100.7/32"}

      iex> KilnCMS.Security.Cidr.allowable("::1")
      {:error, :loopback}
  """
  @spec allowable(term()) :: {:ok, String.t()} | {:error, :invalid | :too_broad | :loopback}
  def allowable(input), do: blockable(input)

  @doc """
  Is `ip` inside any of `cidrs` (strings or parsed)? `false` for an empty list
  and for an address that does not parse.
  """
  @spec any_contains?([String.t() | t()], ip() | String.t() | nil) :: boolean()
  def any_contains?(_cidrs, nil), do: false
  def any_contains?(cidrs, ip) when is_list(cidrs), do: Enum.any?(cidrs, &contains?(&1, ip))

  @doc """
  The range to add for "this address" (#2248): the address itself for IPv4
  (`/32`, an IPv4-mapped address folded to IPv4), and its `/64` for IPv6, since
  a host's IPv6 address changes within its network's `/64` as privacy
  extensions rotate it.

  Also takes an address as text, the way the request context carries it, so
  a counter keyed per client (the human-verification gate's address axis,
  `KilnCMS.Challenge.Gate`) counts one client per IPv6 `/64`.
  `nil` for text that is not an address.

      iex> KilnCMS.Security.Cidr.client_range({203, 0, 113, 7})
      "203.0.113.7/32"

      iex> KilnCMS.Security.Cidr.client_range({0x2001, 0xDB8, 1, 2, 3, 4, 5, 6})
      "2001:db8:1:2::/64"

      iex> KilnCMS.Security.Cidr.client_range("2001:db8:1:2:aaaa::9")
      "2001:db8:1:2::/64"

      iex> KilnCMS.Security.Cidr.client_range("::ffff:203.0.113.7")
      "203.0.113.7/32"

      iex> KilnCMS.Security.Cidr.client_range("not an ip")
      nil
  """
  @spec client_range(ip() | String.t()) :: String.t() | nil
  def client_range(ip) when is_binary(ip) do
    case read_address(String.trim(ip)) do
      {:ok, tuple} -> client_range(tuple)
      _ -> nil
    end
  end

  def client_range(ip) when is_tuple(ip) do
    case address_forms(ip) do
      [{:inet, int} | _] -> format({:inet, int, 32})
      [{:inet6, int}] -> format(mask({:inet6, int, 64}))
      [] -> nil
    end
  end

  def client_range(_), do: nil

  @doc """
  The network an address belongs to, for showing it without naming one host
  (#2245): its `/24` for IPv4 (an IPv4-mapped address folded to IPv4 first)
  and its `/48` for IPv6. `nil` for anything that is not an address, so a
  caller can pass an event's stored `ip` (a string, or `nil`) straight in.

      iex> KilnCMS.Security.Cidr.truncate("203.0.113.7")
      "203.0.113.0/24"

      iex> KilnCMS.Security.Cidr.truncate("2001:db8:1:2::7")
      "2001:db8:1::/48"

      iex> KilnCMS.Security.Cidr.truncate("::ffff:203.0.113.7")
      "203.0.113.0/24"

      iex> KilnCMS.Security.Cidr.truncate("not an ip")
      nil
  """
  @spec truncate(ip() | String.t() | nil) :: String.t() | nil
  def truncate(ip) when is_binary(ip) do
    case read_address(String.trim(ip)) do
      {:ok, tuple} -> truncate(tuple)
      _ -> nil
    end
  end

  def truncate(ip) when is_tuple(ip) do
    case :inet.is_ip_address(ip) and address_forms(ip) do
      [{:inet, int} | _] -> format(mask({:inet, int, 24}))
      [{:inet6, int}] -> format(mask({:inet6, int, 48}))
      _none -> nil
    end
  end

  def truncate(_), do: nil

  @doc """
  The network a sighting's per-network cap groups `ip` into (#3504): its
  `/16` for IPv4 (an IPv4-mapped address folded to IPv4 first) and its `/48`
  for IPv6, as canonical text. `nil` for anything that is not an address, so
  a caller can pass an event's stored `ip` (a string, or `nil`) straight in.

  Wider than `truncate/1`'s `/24`: the cap is meant to bound how many
  sightings one *network* can create, so a spoofer rotating through a whole
  `/16` is one network here, not 256. Every public address `truncate/1`
  turns into a network also yields one here (never `nil`), so the cap sees
  every client the sighting store counts.

      iex> KilnCMS.Security.Cidr.network_block("203.0.113.7")
      "203.0.0.0/16"

      iex> KilnCMS.Security.Cidr.network_block("2001:db8:1:2::7")
      "2001:db8:1::/48"

      iex> KilnCMS.Security.Cidr.network_block("::ffff:203.0.113.7")
      "203.0.0.0/16"

      iex> KilnCMS.Security.Cidr.network_block("not an ip")
      nil
  """
  @spec network_block(ip() | String.t() | nil) :: String.t() | nil
  def network_block(ip) when is_binary(ip) do
    case read_address(String.trim(ip)) do
      {:ok, tuple} -> network_block(tuple)
      _ -> nil
    end
  end

  def network_block(ip) when is_tuple(ip) do
    case :inet.is_ip_address(ip) and address_forms(ip) do
      [{:inet, int} | _] -> format(mask({:inet, int, @network_prefix.inet}))
      [{:inet6, int}] -> format(mask({:inet6, int, @network_prefix.inet6}))
      _none -> nil
    end
  end

  def network_block(_), do: nil

  @doc """
  A range as an alert shows it without naming one host (#2245): a rule
  narrower than a `/24` (IPv4) or a `/48` (IPv6) is widened to that network,
  as `truncate/1` widens an address; a broader rule is shown as it is. A bare
  address is a host rule, and an IPv4-mapped rule is shown as the IPv4 range
  it means. `nil` for anything that is not an address or range.

      iex> KilnCMS.Security.Cidr.truncate_range("203.0.113.7/32")
      "203.0.113.0/24"

      iex> KilnCMS.Security.Cidr.truncate_range("10.0.0.0/16")
      "10.0.0.0/16"

      iex> KilnCMS.Security.Cidr.truncate_range("2001:db8:1:2::/64")
      "2001:db8:1::/48"

      iex> KilnCMS.Security.Cidr.truncate_range("not a range")
      nil
  """
  @spec truncate_range(String.t() | nil) :: String.t() | nil
  def truncate_range(range) when is_binary(range) do
    case parse(range) do
      {:ok, {family, net, prefix}} ->
        format(mask({family, net, min(prefix, @display_prefix[family])}))

      {:error, :invalid} ->
        nil
    end
  end

  def truncate_range(_), do: nil

  # Private, shared and link-local space: an address here is usually a proxy's
  # or a NAT's as seen from the app, not one person's.
  @shared_ranges [
    {:inet, 10 <<< 24, 8},
    {:inet, 172 <<< 24 ||| 16 <<< 16, 12},
    {:inet, 192 <<< 24 ||| 168 <<< 16, 16},
    {:inet, 100 <<< 24 ||| 64 <<< 16, 10},
    {:inet, 169 <<< 24 ||| 254 <<< 16, 16},
    {:inet6, 0xFC00 <<< 112, 7},
    {:inet6, 0xFE80 <<< 112, 10}
  ]

  @doc """
  Is `ip` in private (RFC 1918), carrier-grade NAT (`100.64.0.0/10`), unique
  local (`fc00::/7`) or link-local space? Seen as a client's address, such an
  address is usually a proxy's or a NAT's, so listing it admits everyone
  behind it.
  """
  @spec shared_space?(ip() | nil) :: boolean()
  def shared_space?(ip) when is_tuple(ip), do: any_contains?(@shared_ranges, ip)
  def shared_space?(_), do: false

  # Never a client on the public internet: "this network" and the unspecified
  # address, multicast, the reserved 240/4 block (which holds the limited
  # broadcast address) and IPv6 multicast.
  @non_unicast_ranges [
    {:inet, 0, 8},
    {:inet, 224 <<< 24, 4},
    {:inet, 240 <<< 24, 4},
    {:inet6, 0, 128},
    {:inet6, 0xFF00 <<< 112, 8}
  ]

  @doc """
  Is `ip` a public unicast address: not loopback, not `shared_space?/1`
  (private, carrier-grade NAT, unique local, link-local), not unspecified or
  "this network" (`0.0.0.0/8`, `::`), and not multicast or reserved
  (`224.0.0.0/4`, `240.0.0.0/4`, `ff00::/8`)? An IPv4-mapped address is judged
  as the IPv4 address it carries. Anything that is not an address tuple is
  `false`.

  The documentation ranges (`192.0.2.0/24`, `198.51.100.0/24`,
  `203.0.113.0/24`, `2001:db8::/32`) count as public: no real client arrives
  from them, and the test suites use them as stand-in public addresses.

  The scanner guard's "is this one visitor" test and crawler verification's
  "is this worth a DNS lookup" test both read this, so they cannot disagree.

      iex> KilnCMS.Security.Cidr.public_unicast?({66, 249, 66, 1})
      true

      iex> KilnCMS.Security.Cidr.public_unicast?({0, 0, 0, 0, 0, 0xFFFF, 0x0A00, 0x0001})
      false
  """
  @spec public_unicast?(ip() | nil) :: boolean()
  def public_unicast?(ip) when tuple_size(ip) in [4, 8] do
    not loopback?(ip) and not shared_space?(ip) and not any_contains?(@non_unicast_ranges, ip)
  end

  def public_unicast?(_), do: false

  # Special-purpose space no host on the public internet is numbered from
  # (IANA's IPv4 and IPv6 special-purpose registries), beyond what
  # `public_unicast?/1` already refuses: the documentation ranges, benchmarking,
  # the IETF protocol-assignment blocks (which hold Teredo, `2001::/32`), the
  # deprecated 6to4 relay anycast, 6to4 itself (`2002::/16`) and the new IPv6
  # documentation block. NAT64 (`64:ff9b::/96`, `64:ff9b:1::/48`), IPv4-mapped
  # and IPv4-compatible space need no row: they sit outside `2000::/3`, which
  # `global_unicast_range?/1` requires of every IPv6 range.
  @special_purpose_ranges [
    {:inet, 192 <<< 24, 24},
    {:inet, 192 <<< 24 ||| 2 <<< 8, 24},
    {:inet, 192 <<< 24 ||| 88 <<< 16 ||| 99 <<< 8, 24},
    {:inet, 198 <<< 24 ||| 18 <<< 16, 15},
    {:inet, 198 <<< 24 ||| 51 <<< 16 ||| 100 <<< 8, 24},
    {:inet, 203 <<< 24 ||| 113 <<< 8, 24},
    {:inet6, 0x2001 <<< 112, 23},
    {:inet6, 0x2001 <<< 112 ||| 0x0DB8 <<< 96, 32},
    {:inet6, 0x2002 <<< 112, 16},
    {:inet6, 0x3FFF <<< 112, 20}
  ]

  # 2000::/3, the IPv6 global unicast block.
  @global_unicast_v6 {:inet6, 0x2000 <<< 112, 3}

  @doc """
  Is every address in the parsed range `cidr` a global unicast address that a
  public host could be numbered from? Stricter than `public_unicast?/1`, and
  about a whole range rather than one address: a range that so much as
  overlaps loopback, `shared_space?/1` space, non-unicast space or the
  special-purpose blocks (documentation, benchmarking, `2001::/23`, which
  holds Teredo, 6to4 `2002::/16` and its relay anycast `192.88.99.0/24`) is
  `false`, and an IPv6 range must lie inside `2000::/3`, which leaves out
  NAT64 (`64:ff9b::/96`), IPv4-mapped and IPv4-compatible space too.

  For lists of other parties' addresses that must name real hosts, such as a
  search engine's published crawler ranges
  (`KilnCMS.CrawlerVerification.Ranges.Parser`). Unlike `public_unicast?/1` it
  refuses the documentation ranges.

      iex> KilnCMS.Security.Cidr.global_unicast_range?({:inet, 0x42F94000, 27})
      true

      iex> {:ok, teredo} = KilnCMS.Security.Cidr.parse("2001:0:4136:e378::/64")
      iex> KilnCMS.Security.Cidr.global_unicast_range?(teredo)
      false
  """
  @spec global_unicast_range?(t()) :: boolean()
  def global_unicast_range?({:inet, _net, _prefix} = cidr) do
    not Enum.any?(
      [{:inet, 127 <<< 24, 8} | @shared_ranges ++ @non_unicast_ranges ++ @special_purpose_ranges],
      &overlaps?(cidr, &1)
    )
  end

  def global_unicast_range?({:inet6, _net, prefix} = cidr) do
    prefix >= 3 and overlaps?(cidr, @global_unicast_v6) and
      not Enum.any?(@special_purpose_ranges, &overlaps?(cidr, &1))
  end

  def global_unicast_range?(_), do: false

  defp check_floor(family, prefix) do
    if prefix < @min_prefix[family], do: {:error, :too_broad}, else: :ok
  end

  # A range overlaps loopback when it contains one of its ends: ranges nest, so
  # either it holds the whole of 127/8 (wider than /8, already refused by the
  # floor, but checked here so the guard stands on its own) or sits inside it.
  defp check_loopback({:inet, _, _} = cidr) do
    if overlaps?(cidr, {:inet, 127 <<< 24, 8}), do: {:error, :loopback}, else: :ok
  end

  defp check_loopback({:inet6, _, _} = cidr) do
    if overlaps?(cidr, {:inet6, 1, 128}) or overlaps?(cidr, mapped_loopback()),
      do: {:error, :loopback},
      else: :ok
  end

  # ::ffff:127.0.0.0/104
  defp mapped_loopback, do: {:inet6, @mapped_net ||| 127 <<< 24, 104}

  defp overlaps?({fam, _, p1} = a, {fam, _, p2} = b) do
    {_, n1, _} = a
    {_, n2, _} = b
    shorter = min(p1, p2)
    shift = @bits[fam] - shorter
    n1 >>> shift == n2 >>> shift
  end

  defp overlaps?(_, _), do: false

  defp within?({fam, net, prefix}, {fam, int}) do
    shift = @bits[fam] - prefix
    net >>> shift == int >>> shift
  end

  defp within?(_, _), do: false

  # The forms an address is tested under: its own family, plus the IPv4 it
  # carries when it is IPv4-mapped.
  defp address_forms({_, _, _, _} = ip), do: [to_int(ip)]

  defp address_forms({0, 0, 0, 0, 0, 0xFFFF, hi, lo} = ip),
    do: [{:inet, hi <<< 16 ||| lo}, to_int(ip)]

  defp address_forms(ip) when tuple_size(ip) == 8, do: [to_int(ip)]
  defp address_forms(_), do: []

  defp loopback_form?({:inet, int}), do: int >>> 24 == 127
  defp loopback_form?({:inet6, int}), do: int == 1

  # Fold a mapped range to IPv4 so one range has one spelling.
  defp canonical({:inet6, net, prefix}) when prefix >= 96 do
    if net >>> 32 == 0xFFFF do
      {:inet, net &&& 0xFFFFFFFF, prefix - 96} |> mask()
    else
      mask({:inet6, net, prefix})
    end
  end

  defp canonical(cidr), do: mask(cidr)

  defp mask({fam, net, prefix}) do
    shift = @bits[fam] - prefix
    {fam, (net >>> shift) <<< shift, prefix}
  end

  defp parse_prefix([], bits), do: {:ok, bits}

  defp parse_prefix([text], bits) do
    with true <- Regex.match?(~r/\A\d{1,3}\z/, text),
         n = String.to_integer(text),
         true <- n <= bits do
      {:ok, n}
    else
      _ -> :error
    end
  end

  defp read_address(text) do
    cond do
      not String.valid?(text) -> :error
      String.contains?(text, "%") -> :error
      # Leading zeros in a dotted quad: octal in some stacks, decimal in others.
      leading_zero_octet?(text) -> :error
      true -> :inet.parse_strict_address(String.to_charlist(text))
    end
  end

  defp leading_zero_octet?(text) do
    dotted = text |> String.split(":") |> List.last()

    String.contains?(dotted, ".") and
      dotted
      |> String.split(".")
      |> Enum.any?(&(String.length(&1) > 1 and String.starts_with?(&1, "0")))
  end

  defp to_int({a, b, c, d}), do: {:inet, a <<< 24 ||| b <<< 16 ||| c <<< 8 ||| d}

  defp to_int(ip) when tuple_size(ip) == 8 do
    int =
      ip
      |> Tuple.to_list()
      |> Enum.reduce(0, fn word, acc -> acc <<< 16 ||| word end)

    {:inet6, int}
  end

  defp from_int(:inet, int),
    do: {int >>> 24 &&& 255, int >>> 16 &&& 255, int >>> 8 &&& 255, int &&& 255}

  defp from_int(:inet6, int),
    do: List.to_tuple(for shift <- 112..0//-16, do: int >>> shift &&& 0xFFFF)
end
