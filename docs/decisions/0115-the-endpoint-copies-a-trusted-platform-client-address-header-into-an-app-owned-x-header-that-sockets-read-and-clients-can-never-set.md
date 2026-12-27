# 0115. The endpoint copies a trusted platform client-address header into an app-owned `x-` header that sockets read and clients can never set

- **Status**: accepted (2026-12-17). Replaces item 3 of #2494 (a collab
  token carrying the page's allowlist stamp). It narrows where the
  [admin allowlist](../admin-allowlist.md) relies on its LiveView stamp, and
  it reuses the `CLIENT_IP_HEADER` trust rule of #1548 unchanged. Amended
  2026-12-26 by [#3941](https://github.com/The-Verscienta/kiln_cms/issues/3941):
  the collab token carries the stamp after all, for a handshake without the
  copy, and a refused collaboration connection reloads the page instead of
  falling back to solo editing
  ([ADR 0019](0019-the-admin-allowlist-fails-closed-and-only-the-operator-lifts-it-from-outside.md),
  "Amendment (2026-12-26, #3941)"). The decision below is unchanged.
- **References**: [#2494](https://github.com/The-Verscienta/kiln_cms/issues/2494)
  (admin allowlist follow-ups); [#1548](https://github.com/The-Verscienta/kiln_cms/issues/1548)
  (`CLIENT_IP_HEADER`); [#2248](https://github.com/The-Verscienta/kiln_cms/issues/2248)
  (the admin allowlist and its stamp); [#715](https://github.com/The-Verscienta/kiln_cms/issues/715)
  (sockets resolve the client from `:peer_data` and `:x_headers`).

## The problem

On Fly.io and DigitalOcean App Platform, every request reaches Kiln through
the platform's proxy, so the TCP peer is the proxy. The client's address
arrives in a header of the platform's own: `Fly-Client-IP` or
`do-connecting-ip`. Over HTTP, `KilnCMSWeb.Plugs.ClientIp` trusts that header
when `CLIENT_IP_HEADER` names it and the platform's own environment variables
are present.

A socket can't use the same rule. Phoenix's `:x_headers` `connect_info`
carries only headers whose names start with `x-`, so neither header reaches
`/live`, `/ws/collab` or `/ws/bridge`. Those sockets judged the proxy instead,
which had three effects:

- The admin allowlist trusted a LiveView only through the 5-minute stamp its
  page load left behind.
- The allowlist refused `/ws/collab` outright while a list was on.
- The sign-in form's brute-force budget and the IP block list keyed on one
  address for the whole deployment.

Fixing this inside the app's plugs doesn't work. `use Phoenix.Endpoint`
makes `plug :socket_dispatch` the first plug, so a socket handshake is handed
to its transport before any plug of the app's runs.

The first proposal was to carry the stamp inside the collab token. That
covers `/ws/collab` only, and only while the stamp is fresh. It also needs a
rule for a stale stamp: the owner chose a forced reload over silent solo
editing. `/ws/bridge` and the budgets would stay blind.

## Decision

**`KilnCMSWeb.Endpoint` overrides `call/2`, which runs ahead of the whole
plug pipeline and so ahead of socket dispatch. It calls
`ClientIp.forward_platform_header/1`, which does two things in this order.**

1. On every request, whatever the configuration, it removes every
   `x-kiln-client-ip` header the request arrived with: all of them, not only
   the first, as `Plug.Conn.delete_req_header/2` would. A client can never
   supply the header.
2. Only when `CLIENT_IP_HEADER` is honoured (`{:header, name}` from
   `ClientIp.header_setting/1`, the existing rule) and the request carries
   `name`, it adds one `x-kiln-client-ip` header holding that value. The
   value is checked where it is read, by the same rule as over HTTP: exactly
   one address.

The readers:

- `ClientIp.resolve/2`, used by rate-limit buckets, the IP block list and the
  security log, and `ClientIp.socket_client/2`, used by the admin allowlist,
  read the platform header and then the copy, and only under
  `{:header, _}`. With `CLIENT_IP_HEADER` unset or refused, a copy is ignored
  even if one were somehow present.
- `ClientIp.call/2`, the HTTP plug, never reads the copy. Over HTTP the
  platform header itself is there. So the plug used without the endpoint
  (a second endpoint, a forwarded router) still can't be handed an address.

All three sockets get the fix from this one place.

A handshake without the copy (the request carried no usable platform header)
behaves as before: buckets key on the peer, and `socket_client/2` answers
`nil` ("can't see the client"). The admin allowlist then falls back to the
page's fresh stamp for `/live`, and refuses `/ws/collab` while a list is on.
Keeping the `nil` here, instead of treating the peer as the client, matters:
on these platforms the peer is the proxy, which is never on a list, so
treating it as the client would refuse every join the moment the platform
header went missing.

Railway's `X-Real-IP` already reached sockets and still does. It is copied
too, which changes nothing.

## Consequences

- On Fly.io and App Platform, `/live`, `/ws/collab` and `/ws/bridge` judge
  the client: the admin allowlist, the IP block list, the join budgets and
  the sign-in form's per-address budget. Collaborative editing works with an
  admin allowlist on.
- A gated LiveView there must now have **both** its stamp and its socket's
  own address on the list, as on every other deployment. A dual-stack client
  whose page load used IPv4 and whose WebSocket used IPv6 is refused unless
  both are listed. Self-hosted deployments already worked this way.
- The collab-token stamp of #2494 item 3 is not built, and with it goes the
  stale-stamp reload rule the owner set for it. A refused `/ws/collab`
  reconnect still falls back to solo editing, as before (#2772). That is now
  reached only by a real refusal: the list changed, the address changed, or
  the platform header went missing. A fresh stamp would not have saved any of
  those.
- The residual risk of `CLIENT_IP_HEADER` ([deploy-platforms.md](../deploy-platforms.md#client-addresses-and-rate-limiting))
  now covers sockets too: an app on the platform's private network that
  bypasses the proxy can send the platform header itself. The HTTP gate has
  always trusted that header, so the allowlist's exposure is no wider than
  it was over HTTP.
- `x-kiln-client-ip` is reserved. A proxy in front of Kiln that sets it has
  no effect: the endpoint strips it.
- `KilnCMSWeb.SentryScrubber` masks the header with the other client-address
  headers.

## Alternatives rejected

- **Carry the stamp in the collab token (#2494 item 3):** it covers one socket
  and only while the stamp is fresh, and it needs a reload rule. The budgets
  and `/ws/bridge` stay blind.
- **Ask for the platform header in `connect_info`:** Phoenix offers `x-`
  headers, `:sec_websocket_headers` and a few named ones, but not arbitrary
  headers. Forking the transport to get them is more code than this copy.
- **Copy into the header under the platform's own name with an `x-` prefix
  (`x-fly-client-ip`):** it would look like a platform header to anyone
  reading a log, and Fly or a later proxy could start setting it. An
  app-owned name is unambiguous.
