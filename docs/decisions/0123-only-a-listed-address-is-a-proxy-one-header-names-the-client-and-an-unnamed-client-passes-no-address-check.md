# 0123. Only a listed address is a proxy, one header names the client, and an unnamed client passes no address check

- **Status**: accepted (2026-12-27). It replaces how `TRUSTED_PROXIES` was
  read since #564: any non-empty list turned on every forwarding header for
  every peer, and private ranges counted as proxies without being listed.
  `CLIENT_IP_HEADER`
  ([ADR 0115](0115-the-endpoint-copies-a-trusted-platform-client-address-header-into-an-app-owned-x-header-that-sockets-read-and-clients-can-never-set.md))
  keeps its rule, with one change under "Decision", item 6.
- **References**:
  [ADR 0019](0019-the-admin-allowlist-fails-closed-and-only-the-operator-lifts-it-from-outside.md)
  (the admin allowlist and an API key's networks fail closed);
  [ADR 0026](0026-the-ip-block-list-fails-open-and-covers-dynamic-routes-only.md)
  (the block list does not).
- **Changelog**: the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Upgrade notes and Security.

## The problem

Behind a reverse proxy the TCP peer is the proxy, and the client's address
arrives in a request header. The same address decides rate-limit buckets, IP
blocks, the admin allowlist, the networks of an API key or updater credential,
and what the security log records. So the question "whose address is this?" has
to have one answer, and it must come from the proxy.

The library Kiln used answers a wider question. It reads four headers
(`Forwarded`, `X-Forwarded-For`, `X-Client-IP`, `X-Real-IP`), joins them in the
order they arrived and takes the last address that isn't a proxy. It drops
entries it can't read, counts every private and loopback address as a proxy,
and never looks at who connected. A proxy usually writes one of those headers
and passes the others through, so what the answer rested on was not always
something the proxy wrote.

## Decision

`KilnCMSWeb.Plugs.ClientIp` does the reading itself, by one rule for HTTP and
sockets:

1. **An address is a proxy only if `TRUSTED_PROXIES` lists it.** That includes
   the connecting peer, private ranges and loopback. An unlisted peer's
   forwarding headers are not read, and the peer stands.
2. **One header is read**: the one `TRUSTED_PROXY_HEADER` names,
   `x-forwarded-for` by default, or `x-real-ip`, `x-client-ip` or `forwarded`.
   Any other value believes no header at all and logs one error. It does not
   refuse boot, and it does not fall back to the default: a misspelled
   `x-real-ip` would otherwise believe a header that proxy passes through.
3. **A list header is walked from the right**, over all its copies in order.
   Listed addresses are skipped, and the first other entry decides. If it is
   not an address there is no client. Moving on to the next entry would believe
   something no listed proxy vouched for. At most 32 entries are read.
4. **A single-value header must arrive once, with one unlisted address.**
5. **No client means no access by address.** When a listed proxy names nobody,
   the peer stands as the address for buckets and logs, where too coarse is
   safe. It does not stand for the admin allowlist, a key's networks or an
   updater credential's networks: the proxy may be inside the admitted range,
   and then everyone would be. `ClientIp.access_ip/1` answers `nil` there, as
   `socket_client/2` always has for a socket. A missing header is the same
   case: a probe run on the proxy's host is not an admin.
6. **`CLIENT_IP_HEADER` no longer falls through.** Where it is honoured, a
   request without the header, or with an unreadable one, has no client. It
   used to be judged by the `TRUSTED_PROXIES` rules.

### Beyond the letter of the rule

- **An unlisted peer that sends a forwarding header passes no address check
  either**, while `TRUSTED_PROXIES` is set. Its address stands for everything
  else. The likely cause is a hop the operator forgot to list, and before this
  change such a hop worked. If its address counted as the client's, an
  allowlist that covers the internal network would admit everyone on the day of
  the upgrade. The cost is a client that connects directly, through a proxy of
  its own that adds the header, to a deployment that also has a listed proxy.
- **The same goes for a `TRUSTED_PROXIES` that does not parse**, and for one
  with no entry in it (`,`). It still trusts nothing, but the operator said
  there is a proxy. Blank is unset, because compose files pass an empty string
  for a variable nobody set.
- **And for a `CLIENT_IP_HEADER` that is refused while no list is in effect.**
  The operator expects a platform's proxy, and a forwarding header says there
  is one.
- **With neither variable set, who is let in does not change.** The peer stands
  for access checks too. A client on the internet can send any header, and most
  deployments without either have no proxy. Kiln warns instead, as before. One
  thing differs: a console page's socket now also notices `Forwarded:` (below),
  so behind a proxy that sends only that header the allowlist page warns and
  disables Save, and the IP block and API key pages warn, as they already did
  for `X-Forwarded-For`.

### How a socket knows

A socket handshake receives only `x-` headers, so it can't see that a request
carried `Forwarded:`, and would take an unlisted hop for the client where HTTP
refuses it. `KilnCMSWeb.Endpoint.call/2` therefore adds `x-kiln-forwarded`, `1`
when the request carried any header the detection knows and `0` when it carried
none, whatever the configuration, after removing every copy a client sent: the
same place and method as ADR 0115's copy. It never names an address. It can only
withhold access, and no warning counts it. A handshake without it did not come
through the endpoint. Where a proxy is configured that reads as "forwarded", so
an unlisted peer is refused.

The admin allowlist lets a page's fresh stamp stand in where a socket can't see
the client (ADR 0115). That stays true only where the handshake holds nothing to
read it from: a listed proxy that sent no header of the name
`TRUSTED_PROXY_HEADER` gives, whether it sent none at all or only a different
one, or `TRUSTED_PROXY_HEADER=forwarded`, which no socket receives. Where the handshake shows that the client can't be told (a forwarding
header nothing trusts, or a listed proxy's header that names nobody), the stamp
does not count. A visitor can bring that about by sending a header, and must not
swap an address that would be judged for a stamp that isn't.
`ClientIp.socket_access/2` tells the two apart. The allowlist page does the
same: it neither saves nor confirms a list while its own socket's client can't
be told, because that list would refuse every live page of the console.

## Warnings

Each is logged once per node, and none quotes an address or a header's value:

- a listed proxy sends another forwarding header, but not the chosen one;
- a listed proxy sends the chosen header and it names nobody. The usual cause is
  a listed range that covers the visitors' own addresses;
- the chosen header and another one name different clients;
- an unlisted peer sends the chosen header. The line says whether the peer is
  private, public or loopback, and is latched for each kind, so a stranger's
  public address can't use up the line about a private hop.

A listed peer that sends no forwarding header at all is not logged. A load
balancer's health checks do exactly that, so the line would appear on healthy
deployments. The documentation describes the symptom instead.

## Alternatives rejected

- **Keep all four headers, in a fixed order of precedence.** A proxy that sets
  the second one still passes the first through.
- **Strip the other headers at the endpoint.** It gives the same answer with
  more moving parts, and hides from the operator what the proxy sent.
- **Go on counting private ranges as proxies.** It is convenient, and wrong
  wherever a client can be on a private network: an office, a VPN, a
  neighbouring container.
- **Pick the header by looking at the traffic.** The traffic is what can't be
  trusted.
- **Refuse to boot on a bad value.** A misspelled variable would take the public
  site down, over a setting that has a safe reading.
- **Answer requests without a client with an error.** Health checks and the
  public site need no client address.

## Addition (2026-12-28): `TRUSTED_PROXIES=none`

"With neither variable set" above covers two deployments that look the same to
Kiln: one behind a proxy nobody declared, and one that clients reach directly.
Smart 404 blocking ([ADR 0026](0026-the-ip-block-list-fails-open-and-covers-dynamic-routes-only.md))
has to assume the first, because blocking the proxy would block the site. So it
skips every request with a forwarding header, and on the second kind a client
that sends one is never counted. No header can settle which it is. The operator
can.

**`none` states that there is no proxy.** It is the whole value, trimmed and in
any case. Then:

- the connecting address is the client, over HTTP and on a socket, whatever
  headers or marker the request carries. No header is believed, as when unset;
- the request counts as unforwarded everywhere, so the scanner guard charges it
  to the connecting address, and the warning about an unset list is not logged;
- the admin allowlist, a key's networks and a credential's networks judge the
  connecting address, and a forwarding header no longer makes them refuse the
  request. Saving an allowlist follows: with the list unset, a forwarded request
  can't save one, because the address on view may be a proxy's; under `none` it
  can, and only the connecting address is checked against the new list. Set
  wrongly behind a CDN, `none` therefore lets an admin save a list that holds the
  CDN's address, which admits everyone behind it.

**Beside anything else it is a mistake.** `none,10.0.0.0/8` says both that there
is no proxy and that here is one. It is treated as any other list that does not
parse: nothing is trusted, a forwarded request passes no address check, and one
error says why.

**`CLIENT_IP_HEADER` keeps its rule.** Honoured, it decides. Refused, it says that
a proxy was expected, which `none` denies. The settings contradict each other, so
a forwarded request has no client, as with no list in effect, and the guard skips
it.

**Behind a real proxy `none` is dangerous.** Every visitor is then the proxy, and
the guard may block it. Two things limit that. The guard blocks no address that
isn't public. And the first request with a forwarding header from a loopback,
private or shared address logs one more warning per node, without the address or
the header's value. A CDN or load balancer with a public address can't be told
from a visitor who sends the header, so the documentation says that it counts as
a proxy.

**Unset stays as it was**, but no longer quietly. While smart 404 blocking is on,
the IP block page says that such requests are skipped and which setting ends it,
whether or not its own request was forwarded.

Rejected:

- **Count forwarded requests when the list is unset.** It would block the
  proxy, and so the site, on every deployment that never declared one.
- **Count them only from public peers.** A CDN's address is public.
- **Take a public peer as proof that there is no proxy.** The same objection.
- **A second variable.** Two settings about one fact can contradict each other;
  one can't.

The stored value is a list of one entry, `["none"]`. No range parses from it, so
code that asks whether an address is on the list gets "no" for every address. An
older release reads it as a list that does not parse: it trusts nothing, as when
unset, and logs one error.

## Consequences

- Operators must list every hop, private ones too, and must set
  `TRUSTED_PROXY_HEADER` when the proxy writes a header other than
  `X-Forwarded-For`. The upgrade note says how to check both.
- A visitor whose own address is inside a listed range is taken for a proxy, and
  so has no client address: allowlists and bound keys refuse them. Operators
  must list the proxies' own addresses, not a whole `10.0.0.0/8`.
- `x-kiln-forwarded` is reserved, as `x-kiln-client-ip` is: Kiln strips it from
  every request.
- A socket receives only `x-` headers, so with `TRUSTED_PROXY_HEADER=forwarded`
  no socket behind a listed proxy sees its client. The `/sign-in` form's attempts share one bucket per
  proxy, a page's live connection relies on the page's allowlist stamp, and a
  bound key can't open `/ws/bridge`. `X-Forwarded-For` or `X-Real-IP` avoids
  all three.
- The rule is only as good as the proxy: it must set or append to the header
  named, never pass a client's copy through unchanged.
- Rolling back restores the old reading. The older release ignores
  `TRUSTED_PROXY_HEADER`.
