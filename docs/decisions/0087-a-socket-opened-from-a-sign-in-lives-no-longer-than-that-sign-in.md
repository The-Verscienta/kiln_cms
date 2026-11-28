# 0087. A socket opened from a sign-in lives no longer than that sign-in

- **Status** — accepted (2026-11-26); amended 2026-11-28 (a signed-in
  `/ws/gql` socket re-checks its token row on a timer, #3463).
- **References** — [#2490](https://github.com/The-Verscienta/kiln_cms/issues/2490)
  (collab and GraphQL sockets survived a per-session sign-out);
  [#2489](https://github.com/The-Verscienta/kiln_cms/issues/2489) and
  [#2246](https://github.com/The-Verscienta/kiln_cms/issues/2246) (per-site
  idle timeout and "sign out everyone", which end sessions one at a time);
  [#1823](https://github.com/The-Verscienta/kiln_cms/issues/1823) (an
  account's own *Active sessions*); [#775](https://github.com/The-Verscienta/kiln_cms/issues/775)
  (the collab channel's periodic re-check);
  [#3463](https://github.com/The-Verscienta/kiln_cms/issues/3463) (amendment:
  the `/ws/gql` re-check).
- **Changelog** — the Unreleased section of [CHANGELOG.md](../../CHANGELOG.md),
  under Upgrade notes ([long form](../changelog/unreleased.md#session-bound-sockets-upgrade))
  and Security ([long form](../changelog/unreleased.md#session-bound-sockets)).

## The problem

Kiln ends sign-ins in two sizes. Per account: *Sign out everywhere*, a
password change or reset, an erasure, a demotion. Those revoke every token
and broadcast on the user's topic, which every socket's `id/1` names, so every
socket closed. Per session: one row from *Active sessions*, "all other
sessions", the site's idle timeout, the site's *Sign out everyone*, the
browser's own **Sign out**. Those revoke one token row and must leave the
account's other sessions alone (#2489: a site's sign-out must not reach the
same person on another site).

`SessionEviction.evict_session/2` reached a session's LiveViews, which listen
on a per-session topic. It reached nothing else. `/ws/collab` authenticated
with a 24-hour `Phoenix.Token` that named only the user, and `/ws/gql` with a
bearer JWT it never looked at again after the connect. Both sockets were
known to the server only by user. So the Sessions page said a browser was
"signed out now" while its collaborative-editing room went on writing to the
document for up to a day, and a GraphQL socket opened with the revoked token
went on answering queries. The collab channel's 30-second re-check (#775)
reloaded the user, not the session, and could not see it.

## The decision

**Every socket opened from a sign-in names that sign-in, and is closed with
it.**

- **The credential carries the session.** The collab token gains `"j"`, the
  jti of the browser session whose editor minted it
  (`KilnCMSWeb.CollabSocket.token/3`). A page that cannot name its session
  gets no token and edits on its own: there is no way to mint a collab token
  that a per-session sign-out cannot reach. A `/ws/gql` socket takes the jti
  from the bearer JWT it verified (`KilnCMSWeb.BearerAuth.verify_token/1`).
- **One broadcast reaches all of a session's sockets.** Every per-session
  sign-out broadcasts a `%Phoenix.Socket.Broadcast{event: "disconnect"}` on
  `SessionEviction.session_socket_topic/1`, which both sockets subscribe to at
  connect, after their last refusal. The two broadcasts in
  `evict_session/2` (pages and sockets) are guarded separately, so a failure
  in one does not skip the other. The browser's own Sign out sends only the
  socket half (`disconnect_sockets/2`): its pages are on their way to the
  sign-out redirect, and telling the other tabs at once would show them
  "signed out from another device".
- **A backstop reads the row.** A broadcast can be lost between nodes, sent by
  a node on an older release, or never sent by a path that revokes without
  one. The collab connect and its 30-second re-check read the session's row
  and refuse anything but a live, unexpired `"user"` sign-in of this account
  that the site's `IdleTimeout` would let a page through on
  (`CollabSocket.session_refused?/3`). Every `/ws/gql` document reads the
  bearer's row and is refused with `extensions.code: "unauthenticated"` once
  it is revoked, expired or gone (`GraphqlLimits.SocketSession`), and a
  signed-in `/ws/gql` socket re-reads the same row on a timer (see the
  amendment below).
- **The site's rules follow the credential, not the socket.** A collab token
  is always minted from a browser session on the site, so the connect applies
  the site's idle, binding and watermark rules, and the re-check can expire an
  idle session whose pages are all closed. `/ws/gql` applies none of them,
  because `/gql` applies none to a bearer and a headless token from
  `POST /api/auth/sign_in` is bound to no site: running `IdleTimeout` on it
  would revoke it as "older than the watermark" (#2489 decided that a site's
  sign-out does not reach headless tokens).
- **Per-account eviction is unchanged.** `id/1` stays per user on both
  sockets, so everything that signs an account out everywhere still closes
  every socket it has.

## Rejected

- **A per-session `id/1`.** Phoenix allows one id per socket. Making it the
  session would lose per-account eviction, the more important of the two.
- **Sending the disconnect on the LiveViews' own topic.** `Phoenix.Socket`
  closes only on a `%Broadcast{event: "disconnect"}`; a LiveView on
  `user_session:<jti>` without a catch-all `handle_info/2` would crash on it.
  Hence a second topic.
- **Per-account eviction for per-session triggers.** Simple, and wrong: a
  site's idle timeout would close the same person's rooms on other sites and
  devices.
- **Relying on the re-check alone, or a shorter token lifetime.** It leaves a
  30-second (or token-lifetime) window where the session is signed out on
  every page but still editing, which is the gap the issue was filed about.
- **Applying site rules to every `/ws/gql` bearer.** See above: it revokes
  headless tokens.
- **Encrypting the collab token so the jti is not readable in the page.** A
  node on the previous release must be able to verify a new token during a
  rolling deploy, and a jti authenticates nothing on its own: every use
  checks the row's subject against the account presenting it.
- **Accepting a token without `"j"` indefinitely.** It would leave a way to
  hold a room that no per-session sign-out reaches. Legacy tokens are
  accepted for the one release that has to tolerate old nodes, and removed in
  the next.

## Amendment: `/ws/gql` re-checks its row on a timer (#3463)

As first decided, a `/ws/gql` socket read its row only when it was sent a
document. A socket that only holds subscriptions sends none, so after a
revocation whose broadcast never arrived it kept receiving pushes until it
reconnected, and nothing closed it when its JWT expired.

**A signed-in `/ws/gql` socket now re-reads its bearer's token row by
primary key every `KilnCMSWeb.SocketReauth.interval_ms/0` (30 seconds, the
collab room's interval), in its own process, and closes with
`{:shutdown, :disconnected}`, as the broadcast closes it, once the row is
gone, is no longer a `"user"` row, or is past its `expires_at`.** The rule is
`GraphqlLimits.SocketSession.verdict/2`, the one every document already
applies. The first tick lands at a random point in the second half of the
interval, so a deploy's reconnect wave does not read all at once and the
bound stays one interval. Anonymous sockets and refused connects arm no
timer.

- **Not a check on each push.** AshGraphql resolves a subscription document
  once for every socket that shares its `context_id` (a hash of arguments,
  actor and tenant, with no jti), so two sockets of one user share one
  resolution and a per-push check cannot tell them apart. And it resolves on
  the node that published the change, so the check would need the cross-node
  message whose loss it is meant to cover. A timer runs where the socket is,
  against the Postgres every node shares.
- **Cost.** One primary-key read of `tokens` per signed-in socket per
  interval, however busy the site is: about 33 reads a second per 1,000 open
  sockets at the default.
- **The read blocks the socket's process.** Under database pressure the
  socket's pushes queue behind it, as a collab room's do behind its re-check.
- **Fail-open.** A row that cannot be read keeps the socket and re-arms the
  timer, as every other session check does on a database blip, with one
  warning per socket per outage rather than one per tick.

## What it leaves open

- A collab token minted before the upgrade names no session; it is accepted,
  per account, until it expires (24 hours after the last old node stops).
- During a rolling deploy, a node on the older release revokes sessions
  without the socket broadcast, which leaves both sockets to their re-checks;
  and a `/ws/gql` socket held by a node on the release before #3463 has no
  re-check until that node drains and the client reconnects to a newer one.
- A token row that cannot be read fails open on both sockets, as on every
  other door.
- The collab check costs one primary-key read and a cached policy lookup per
  re-check (every 30 seconds and every 200th update); the `/ws/gql` re-check
  one primary-key read per signed-in socket every 30 seconds.

## When to revisit

When a new kind of socket or long-lived connection is opened from a sign-in:
it must subscribe to `session_socket_topic/1` and check its session's row, or
this record is wrong. And when the legacy collab clauses are removed, the
first residual above goes with them.
