# 0102. A monitoring read never makes an outbound request, and deployment-wide data sits behind the host site's allowlist

- **Status** — accepted (2026-12-08), recording two choices that shipped with
  #2571 in 1.12.0.
- **References** — [#2571](https://github.com/The-Verscienta/kiln_cms/issues/2571)
  and [#3135](https://github.com/The-Verscienta/kiln_cms/pull/3135), the plugin
  health endpoint; [#3139](https://github.com/The-Verscienta/kiln_cms/issues/3139),
  which asked for this record;
  [ADR 0032](0032-a-default-on-check-that-tells-a-third-party-about-the-installation-follows-the-update-check-switch.md)
  for what a plugin health check tells hex.pm. The follow-ups that build on
  this record: [#3136](https://github.com/The-Verscienta/kiln_cms/issues/3136)
  (a supported way for automation to fill a cold node's cache) and
  [#3137](https://github.com/The-Verscienta/kiln_cms/issues/3137) (a
  deployment-level allowlist).
- **Changelog** — [1.12.0, Added](../changelog/v1.12.0.md#plugin-health-api).

## The problem

`GET /api/security/plugin-health` gives a monitor each installed plugin's
health, so it can alert on the plugin rather than on the posture's one
**Installed plugins** line. Two things about it outlive the release that
added it.

The first is what a read may cause. The answer comes from
`Kiln.Plugins.Health`, which asks hex.pm about each plugin's package and
version and reads the security notices feed. ADR 0032 records that those
requests tell a third party which plugins, at which versions, the
installation runs, and that they follow the update-check switch. A monitor
polls. If polling could start a check, then anyone holding a monitoring key
could make the server send those requests on demand, and every node a load
balancer routes the monitor to would send its own round.

The second is who may read it, and from where. Which plugins are installed,
at which versions, and what is wrong with them describe the whole
installation, not a site. But every network gate Kiln has belongs to a site:
the admin allowlist is a site setting, and the request reaches the endpoint
on some site's host.

## Decision

- **A monitoring read never makes an outbound request, even on a cold
  cache.** `KilnCMS.Security.PluginHealthReport`'s `:cached` action answers
  `Kiln.Plugins.Health.cached/1` and nothing else: no `check/1`, no
  `warm/1`, nothing in the background. A node with no fresh check answers
  `200` with `state: "not_checked"` and an empty `plugins` list, without a
  `retry-after`. The cache is filled where it was before: a platform
  administrator opening **Operations → System** or **Security posture**, or
  calling `GET /api/security/posture`, on that node. The cache is per node,
  so `state` and `checked_at` describe the node that answered.
- **Deployment-wide data is gated by the allowlist of whichever site's host
  the request uses.** The route is in the `[:admin_allowlist_api, :no_store,
  :api]` pipelines, like the posture's: the host site's admin allowlist
  first, then the `:api` rate limit, then the credential, then the policy.
  The policy is the deployment-wide part: `forbid_if DraftWriteKey`, then
  `authorize_if PlatformAdmin`, so a site administrator is refused even on
  their own site's host, as on **System → Plugins**. The body is the same on
  every host and names no site; the host decides only whose allowlist
  applies.

## Rejected

#3135 argued the first and third of these in writing; #3139 adds the
second, which falls to the same reason as the first.

- **Folding the breakdown into the posture body.** `GET
  /api/security/posture` is a site's report, readable by that site's
  administrators, with the deployment's checks added for a platform
  administrator. Its plugin check (`KilnCMS.Security.Posture.Checks.PluginHealth`)
  calls `Kiln.Plugins.Health.warm/1` on a cold cache and answers `unknown`
  until the round ends. Putting the per-plugin breakdown there would make
  the breakdown a read that starts requests, which is the thing the first
  decision rules out.
- **A `?include=` parameter on the posture endpoint.** The same objection,
  and one URL whose side effects would then depend on a query parameter. A
  separate route keeps one rule per route: the posture may warm, plugin
  health never does.
- **Warming in the background when the cache is cold.** The posture check
  already does this, so it looked free. It would let a monitor's polling,
  or anyone holding a platform administrator's `read` key, drive requests to
  hex.pm and the notices feed, each disclosing the installed plugins (ADR
  0032), on every node the monitor reaches. Answering `not_checked` costs a
  monitor one stale poll; starting a check costs the installation a
  disclosure it did not choose.

## Consequences

- A monitor can see `not_checked` after a deploy, after a restart, and on
  any node no platform administrator has visited. The API guide's
  [Set up a plugin health monitor](../api.md#set-up-a-plugin-health-monitor)
  tells operators to call `GET /api/security/posture` with the same key,
  which does warm. A supported way for automation to fill a cold node's
  cache is #3136; whatever it becomes, it must be a request whose purpose is
  to warm, not a side effect of a read. (#3136 added
  `POST /api/security/plugin-health/check`, a forced check floored at once
  a minute per node, refused to a `read` key; the guide now leads with it.)
- A platform administrator's credential, used on the host of a site that has
  no allowlist, reads the plugin inventory from any network. The posture's
  deployment checks and **System → Plugins** have the same gap. The
  threat model records the gap. A deployment-level allowlist is
  #3137; until then, the site allowlist is the only network gate, and an
  operator who wants one has to list the monitor's network on every site
  whose host it might call, or call only one host.
- The tests pin the first decision: on a cold cache the controller test
  stubs every outbound request with `Req.Test`, refutes that any was made,
  and refutes that a warmer started.

## When to revisit

When #3136 or #3137 is decided. A warm trigger changes how a monitor gets an
answer, not whether a read may fetch; a deployment-level allowlist would
replace the second decision, and this record should then gain a status line
naming the one that replaced it.
