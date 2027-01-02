# Runtime / marketplace extensibility — decision & marketplace design

**Status:** decision (amends nothing — it *ratifies* the stance D18/D4 already
took) plus a design for the "marketplace" future those decisions deferred.
**Issue:** [#333](https://github.com/The-Verscienta/kiln_cms/issues/333).
**Relies on:** `Kiln.Plugin` (D18, `docs/plugin-system-plan.md`), dynamic
content types (D17, `docs/dynamic-content-types-plan.md`), `Kiln.FieldType`,
declarative editorial automation (#342).

## TL;DR

> **Kiln does not hot-load arbitrary plugin *code* at runtime, by design.**
> A plugin is compile-time OTP code activated by one config line (D18). The
> "marketplace" is a catalog of **vetted, git-distributed, compile-time
> plugins** — Mix dependencies on `kiln_plugin`, or vendored into `projects/` when they need the core (#1909) — installers, not a code-execution sandbox — plus the parts of a
> live instance that are *already* extensible without code: dynamic content
> types (D17), the `Kiln.FieldType` registry, and declarative automation
> rules (#342). A genuine runtime-code story (out-of-process plugins, a WASM
> runtime) is a separate, dedicated, security-reviewed effort, deferred until
> a proven demand justifies it.

## 1. The decision: no runtime hot-loading of arbitrary code

The issue itself flags the instinct — "Hot-loading arbitrary OTP code is a big
security/stability surface." That instinct is correct and load-bearing.

### Why the BEAM makes this the wrong target

OTP genuinely supports hot code loading, so it is tempting to reach for it. The
problem is not *whether* code can be loaded — it is *what confines it once
loaded*:

- **There is no in-process sandbox on the BEAM.** Hot-loaded code runs in the
  *same node*, in the *same VM*, with the *same privileges* as core. A loaded
  module can call `System.cmd/2`, read or `:sys.get_state/1` any process,
  open the database with full credentials, spawn unlimited processes, or crash
  the scheduler. There is no capability boundary — no seccomp, no namespace,
  no per-module permission — that a plugin could be confined to. Erlang's
  distribution security model assumes *mutually trusting* nodes; it is not an
  isolation primitive.
- **Untrusted third-party code therefore means full compromise.** The moment
  arbitrary code from a marketplace runs in-node, every guarantee above it is
  void: an attacker's "star-rating widget" can exfiltrate secrets or tamper
  with published artifacts.
- **It contradicts what Kiln sells.** Kiln's differentiators — immutable
  published artifacts, supervision-tree reliability, content provenance
  (#4/#5) — all assume the node is *trusted*. Other CMS marketplaces
  (Strapi/Craft/Directus) run on Node/PHP VMs that *also* lack strong
  in-process isolation; they accept that risk because their trust story is
  weaker to begin with. Adopting their model would trade away exactly the
  property Kiln is built to offer.

Compile-time inclusion, by contrast, puts every line of a plugin through the
same review, `mix kiln.plugins.doctor`, CI gate, and release build as core
code. Trust is established *before* the code is in the node, which is the only
point at which the BEAM lets you establish it.

### What a genuine runtime-code story would require

This is not an incremental feature flag away — each option below is a major
architecture project with its own threat model, and all are explicitly
deferred until proven demand justifies the investment:

- **Out-of-process plugins.** Run untrusted extension code as a separate OS
  process (or container) behind an RPC/port boundary, with an explicit,
  narrow protocol (think Language Server Protocol, or `erlang:open_port/2`
  with a byte contract). The OS enforces the isolation the BEAM cannot.
- **Separate, restricted BEAM nodes.** Give plugins their own node with a
  constrained distribution channel and no shared ETS/Mnesia; the core node
  brokers every capability. Distribution hardening and a capability broker are
  the hard parts.
- **A WASM runtime (e.g. [Wasmex](https://hex.pm/packages/wasmex)).** Compile
  plugin logic to WebAssembly and run it in a sandbox with an explicit host
  ABI — memory-isolated, syscall-free by default, capabilities granted one at
  a time. The most promising path for *true* third-party code, but it forces a
  narrow value-passing ABI (no sharing Ash structs/PIDs), a defined extension-
  point surface, and resource metering. A dedicated effort, not a bolt-on.

None of these is required for the marketplace below, which delivers the
practical value of "extend my instance" without opening any of these fronts.

## 2. The marketplace: vetted compile-time plugins + data-driven runtime config

The realization behind this design: **most of what a "live marketplace"
delivers elsewhere, Kiln can offer as data or as vetted installers — with no
runtime code loading at all.**

### 2a. Catalog of vetted, distributable plugins

A "marketplace plugin" is an ordinary `Kiln.Plugin` (D18) kept in **its own
git repository**. It reaches a site one of two ways, and which one depends on
what it contributes:

| Shape | How it's installed | What it can contribute |
|---|---|---|
| **Mix dependency** — Hex, `git:` or `path:` | Depends on [`kiln_plugin`](https://github.com/The-Verscienta/kiln_cms/blob/main/sdk/kiln_plugin/README.md), the package the plugin contract ships in (#1909); the site lists it in the overlay's `config/project_deps.exs` (#1967) | Blocks, field types (no colocated client hooks), spam checks, advisory checks, image backends, human-verification providers (`challenge_providers/0`, from `kiln_plugin` 1.4), security posture checks (`security_checks/0`, from `kiln_plugin` 1.4), backup destinations (`backup_destinations/0`, from `kiln_plugin` 1.5), nav items, supervision children, Oban queues; routes only to a LiveView that doesn't `use KilnCMSWeb`; plug routes (`plug_routes/0`, from `kiln_plugin` 1.4) to any Plug, needing only `plug` |
| **`projects/<name>/` overlay** | Vendored into the overlay and compiled inside the core | Everything above, plus content types (`KilnCMS.CMS.Content`), Ash domains, and LiveViews built on `KilnCMSWeb`. A plugin whose domains own tables declares what the staging scrub does to each (`staging_scrub/0`, from `kiln_plugin` 1.5) |

A dependency compiles before the core and sees only its own dependencies, so
it can build on `kiln_plugin` but not on anything that lives in the core.
That is the whole split: a plugin that needs the core's repo, domains,
policies or web layer is an overlay.

1. **Add it** — as a dependency: one entry in the overlay's
   `config/project_deps.exs` (#1967), written as in a `mix.exs` deps list:
   `{:kiln_ratings, "~> 1.0"}` (Hex) or a `git:`/`path:` dep. The core's
   own `mix.exs` and `mix.lock` never change: while that file exists, Mix
   locks into `config/project.lock`, seeded from `mix.lock` so the core's
   dependencies stay at the release's versions. Both files are git-ignored
   in the core and committed in the overlay, like `config/project.exs`, and
   `mix kiln.update` re-seeds the lock when it moves the pin. The image build
   holds to that lock and fails when it is out of date: run `mix deps.get` and
   commit it. An entry may
   not set `override: true`. As an overlay: copy, `git subtree` or
   `git submodule` the plugin's repository into `projects/<name>/` in your
   overlay, pinned to a tag.
2. **Register it** — one line: `config :kiln_cms, :plugins, [Ratings.Plugin]`
   (plus its domains in `:ash_domains`/`:content_domains` if it ships content
   types — Ash's own mix tasks read those keys directly).
3. **Verify** — `mix kiln.plugins.doctor` (already gates precommit) asserts the
   contract holds: domains registered, no block/field-type/queue name
   collisions, well-formed routes (plug routes: no core path, no overlap with
   another plugin's), and, for a dependency, that its
   `kiln_plugin` requirement accepts the version the core bundles. (The core
   takes `kiln_plugin` with `override: true`, so Mix itself never checks it.)
   With `config/project_deps.exs` it also fails a core dependency that moved
   in `config/project.lock`, notes a plugin installed there but not
   registered, and names each plugin's source.
4. **Discover what's installed** — `mix kiln.plugins.list` prints every
   installed plugin with its catalog metadata and contribution surface.
   Every callback it reads is plugin code, so it and **Operations → System
   → Plugins** read each plugin under a one-second deadline (#3846). A
   plugin that doesn't answer in time, or fails when asked, is listed as
   "couldn't be read" (its security checks alone, or the whole plugin when
   `name/0`, `domains/0`, `blocks/0` or another callback is what failed),
   not as one that contributes nothing. In `mix kiln.plugins.list` that is
   `contributes: couldn't be read (it took too long)` or
   `security checks: couldn't be read (it failed)` under the plugin.
   `mix kiln.plugins.doctor` reads under the same one-second deadline
   (#3812, #3854): a manifest callback that blocks or raises is one problem
   line (`my_plugin: blocks/0 did not answer within 1000 ms`), a plugin whose
   `name/0` does is named by its module, and each module a plugin contributes
   (a block, a field type, an image backend, a backup destination, a
   verification provider) is checked under a deadline of five seconds, with a
   line naming the module and the step that blocked. The other checks still
   run. A callback the core needs that a hand-written `@behaviour Kiln.Plugin`
   leaves out is a line too (`my_plugin: oban_queues/0 is missing`). The task
   compiles the project first, and compiling reads some of the same callbacks with no deadline, so a plugin that blocks there hangs
   `mix compile` instead.
5. **Keep checking it after it ships** — **Operations → System → Plugins**
   (platform admins) compares each plugin from Hex with hex.pm (has the
   package changed there since this build, is the release retired, has the
   package had no release for 24 months, `KILN_PLUGIN_STALE_MONTHS`), with
   the security notices feed, and with the `kiln_plugin` this core bundles
   (does the plugin's requirement accept it). The Security posture page summarizes it
   as an Installed plugins line (#2244). **Check plugins now** re-asks
   instead of waiting for the cache, at most once a minute; a monitor can do
   the same with `POST /api/security/plugin-health/check`, which shares that
   once-a-minute floor per node
   ([Start a plugin health check](api.md#start-a-plugin-health-check)). With
   `KILN_PLUGIN_HEALTH_CHECK` off, a plugin that nothing flags reads
   **Not checked** rather than OK. System, Security
   posture and **Check plugins now** share one check per server: a page
   opened while one runs waits for it (up to 90 seconds) instead of asking
   hex.pm again, and closing the page doesn't stop it. A check stops at 75
   seconds; a plugin it didn't reach by then reads Unknown, and what it got
   is cached for 15 minutes (#2565). Each check asks first about the
   plugins that have gone longest without an answer, so on a slow hex.pm
   the ones a check missed lead the next
   ([#3165](https://github.com/The-Verscienta/kiln_cms/issues/3165)).
   `mix kiln.plugins.list --health` runs the same check from the command
   line, on its own. There is no registry behind it: hex.pm
   and kilncms.dev's notices are the sources. An unreachable source makes a
   plugin unknown, never OK, and git and path plugins can't be checked
   against Hex. Asking hex.pm tells it the plugin's package name and
   version; `KILN_PLUGIN_HEALTH_CHECK=false` stops those requests
   (`KILN_UPDATE_CHECK=false` does too, unless the first is set), while the
   local `kiln_plugin` requirement check still runs. See
   [Check your installed plugins](security-posture.md#check-your-installed-plugins)
   and [Plugin system §7](plugin-system-plan.md#7-plugin-health-checks-2244).

**What Kiln keeps of a plugin's error.** An error can quote the request that
failed, and with it a key or a private address. So since KilnCMS 1.19, what a
spam check, an advisory check, an image backend, a posture check, a backup
destination or a `staging_scrub/0` raises is logged, and shown where Kiln shows
it, by its kind: `RuntimeError`, not its message. An HTTP client's own error
keeps its message (`timeout`), because Kiln knows what it can hold. Of a returned reason Kiln
keeps an atom, or the tag and status of a tuple (`{:http_status, 429}`), never
a response body. Two answers are shown as written, because they are meant for a
person: the string in a backup destination's `{:error, "…"}` and the one in an
image backend's `check/0`. While you develop, `mix kiln.plugins.doctor` prints
the message of what the callbacks it runs raise.

The `mix kiln.gen.plugin <Name>` scaffold produces a distribution-shaped
skeleton in `projects/<name>/`, registered in that directory's `project.exs`
(active once copied to `config/project.exs`, or built with
`--build-arg PROJECT=<name>`); an overlay plugin is that directory, filled in
and published as its own git repository. A dependency plugin is an ordinary
Mix project depending on `kiln_plugin`: `mix kiln.gen.plugin <Name> --dep`
scaffolds one at `../<name>` (or `--path`), and `sdk/fixtures/dep_plugin` is
a worked, CI-compiled example.

No generator writes content types into a plugin's own domain yet:
`mix kiln.gen.content` registers every type on the core `KilnCMS.CMS`, and
has no `--domain` option. Write an overlay plugin's types by hand on
`use KilnCMS.CMS.Content, type: …, domain: <Plugin>.Catalog`, with
`projects/example/catalog.ex` and `projects/example/catalog/` as the
template. The notice `mix kiln.gen.plugin` prints when it finishes lists
every step: uncomment `domains/0` in the generated plugin, register the
domain in `:ash_domains` and `:content_domains` in
`projects/<name>/project.exs`, move the migrations and snapshots
`mix ash.codegen` writes into the overlay's `priv/`, and add each type's
search-vector migration (`KilnCMS.Migrations.add_search_vector/1`, gated by
`mix kiln.search.check`)
([Plugins](extending-content.md#5-plugins-d18) has the rest).

#### Plug routes: webhooks, JSON endpoints, feeds (`plug_routes/0`, #2272)

`public_routes/0` mounts a LiveView page. For an endpoint with no page, such as
a webhook receiver, a small JSON API, a form handler or a feed variant, a
plugin declares `plug_routes/0` (`kiln_plugin` 1.4; a plugin using it requires
`{:kiln_plugin, "~> 1.4"}`). It is for content-adjacent endpoints; it is not a
place to build an application backend.

```elixir
@impl Kiln.Plugin
def plug_routes do
  [
    # {verb, path, plug_module, plug_opts}: a Phoenix controller is a Plug
    # whose opts is the action atom.
    {:post, "/hooks/ratings", KilnRatings.WebhookController, :create},
    {:get, "/ratings/summary.json", KilnRatings.SummaryPlug, []},
    # {:forward, path, plug_module, plug_opts}: everything below the path,
    # with the path stripped. A Plug.Router is the usual target.
    {:forward, "/ratings/feeds", KilnRatings.FeedRouter, []}
  ]
end
```

The verb is `:get`, `:post`, `:put`, `:patch`, `:delete` or `:match` (any
method). `:get` also answers `HEAD`. `plug_opts` is baked into the router at
compile time, so it must be a plain term (atoms, strings, numbers, lists,
maps), not a function or a pid. A route may not be written against
`Phoenix` itself: the contract needs only `plug`, so the plugin works as a
Mix dependency. `sdk/fixtures/dep_plugin` is a worked example of both shapes.

What the core does with it:

- **Placement.** Mounted before the content-delivery catch-alls, like
  `public_routes/0`, so a plugin path wins over a content slug of the same
  name. The first segment of every plug and public route is therefore
  reserved (#2898): a page slug, the first segment of a path alias, or a
  dynamic content type's segment equal to it is refused with the
  reserved-slug error. Records saved before the plugin was installed are
  not changed, and still shadowed; after installing a plugin, run
  `mix kiln.reserved_paths` (in a release,
  `bin/kiln_cms eval 'KilnCMS.Release.reserved_paths()'`) to list them. It cannot sit under `/editor`, `/api`, `/gql` or `/mcp`, or under any
  other first segment a core route already owns. The first segment must be
  static (`/hooks/:id` is fine, `/:thing/x` is not).
- **No session, no CSRF, no `accepts`.** The caller is a machine. There is no
  `current_user`: the plugin authenticates its own caller (an HMAC, a token),
  and nothing here is an admin or editor surface. No HTML or browser pipeline
  is offered; a plugin that needs a page uses `public_routes/0`.
- **Tenant.** The endpoint has already resolved the request's organization:
  `conn.assigns.current_org`. A plugin that reads or writes content must pass
  `tenant:` to Ash itself; nothing sets it for the plugin.
- **Rate limit.** Per client address, 300 requests a minute, in its own bucket
  (`:plugin_endpoint`), apart from the core APIs. It bounds floods, not
  guessing: authorization is the plugin's.
- **Raw body.** For a plugin path the request body is kept byte for byte in
  `conn.private[:raw_body]` for **any content type** (JSON, form, `text/plain`,
  `application/octet-stream`, XML, …), so an HMAC over the exact bytes can be
  verified. The body is read for you: `Plug.Conn.read_body/2` in the plugin
  returns `""`, and `conn.params` holds only the query and path params. A
  request that sends a body with no `content-type` is treated as
  `application/octet-stream`. The cap is 1 MB; over it the request is refused
  with `413` before it reaches the plugin (`Content Too Large`, as plain
  text, or the JSON error envelope for a client that accepts JSON). Two
  exceptions: `multipart/*` is parsed into `conn.params` and has no raw bytes
  (and is spooled to disk under the endpoint's 8 MB limit before the plugin
  runs, so don't take multipart webhooks), and a body larger than 1 MB is not
  possible on a plugin path — large uploads belong behind an authenticated
  core API, not a plugin route. `GET` and `HEAD` carry no body.

  *Decision (#2272):* the core could have left types it has no parser for
  unread and let the plugin read them. It doesn't, because the plugin would
  then read with Plug's default 8 MB on a route nobody has authenticated yet,
  and signature verification would depend on the sender's content type.

- **Credentials in the path.** If a path parameter carries a secret (a
  one-time link, an unsubscribe token), put `token` or `secret` in its name:
  `{:get, "/ratings/confirm/:token", …}` or `:vote_secret`. The core reads the
  router for such names, writes the request log line with that segment as
  `[FILTERED]`, and never records the path in the 404 list
  ([Request log lines for token links](observability.md#request-log-lines-for-token-links),
  #2449). Any other name (`:code`, `:key`, `:sig`) is logged as written. The
  same holds for a `public_routes/0` path. A `:forward` is opaque here: the
  router lists only its mount point, so the sub-router's own paths are never
  matched, and a forwarded plug must keep credentials out of its paths (use a
  header or the request body).
- **Compile time.** A malformed entry stops the build with an error naming the
  plugin. `mix kiln.plugins.doctor` reports all of them at once, plus a path a
  core route owns, and any overlap, on whole path segments, with another
  plugin's plug or public routes (`/hooks` does not overlap `/hooks-extra`; a
  `:forward` overlaps everything below it). `mix kiln.plugins.list` and System
  → Plugins count the routes.

A plugin built against `kiln_plugin` older than 1.4 (or one that hand-rolls the
behaviour) has no such function; the core treats it as declaring none.

##### A webhook receiver: authenticate, tenant, actor

A plug route runs in the `:plugin_endpoint` pipeline, which has no session. So
`conn.assigns.current_user` is **never set**, and the tenant exists only as
`conn.assigns.current_org` (the endpoint resolved it from the Host header).
Nothing passes either to Ash for you, and tenancy fails open: a content call
without `tenant:` quietly runs against the default org, so a missing org is not
an error, it is a write into the wrong site. A plugin that touches content does
three things itself, and fails closed at each:

1. **Authenticate the caller.** An HMAC over the exact bytes, taken from
   `conn.private[:raw_body]`. Compare with `Plug.Crypto.secure_compare/2`.
2. **Take the tenant from `conn.assigns.current_org`** and pass it as `tenant:`
   on every Ash call.
3. **Name the actor** and pass it as `actor:`, so the resource's policies decide
   what the hook may do. Use a dedicated service account (an editor in the orgs
   it serves), not `authorize?: false`. The one unauthorized call is loading
   that account: a user can read only itself, and it is looked up by an id from
   operator configuration, never from the request.

```elixir
defmodule KilnRatings.WebhookPlug do
  @behaviour Plug
  import Plug.Conn

  # The plugin compiles before the core, so the core's modules are called at
  # run time. This silences the compiler's "undefined module" warning.
  @compile {:no_warn_undefined, [KilnCMS.CMS, KilnCMS.Accounts]}

  def init(action), do: action

  def call(conn, :webhook) do
    with {:ok, secret, actor_id} <- config(),
         :ok <- verify_signature(conn, secret),
         {:ok, org} <- fetch_org(conn),
         {:ok, actor} <- fetch_actor(actor_id),
         {:ok, event} <- decode(conn) do
      record(conn, event, actor, org)
    else
      {:error, status, message} -> send_resp(conn, status, message)
    end
  end

  # 1. Authenticate. The core keeps the raw body for every content type but
  #    multipart, which has none to sign, so it is refused rather than guessed at.
  defp verify_signature(conn, secret) do
    raw = conn.private[:raw_body]
    given = conn |> get_req_header("x-signature") |> List.first()
    expected = "sha256=" <> Base.encode16(:crypto.mac(:hmac, :sha256, secret, raw || ""), case: :lower)

    cond do
      not is_binary(raw) -> {:error, 400, "a raw body is required"}
      is_binary(given) and Plug.Crypto.secure_compare(given, expected) -> :ok
      true -> {:error, 401, "bad signature"}
    end
  end

  # 2. Tenant: the endpoint's, never a fallback.
  defp fetch_org(conn) do
    case conn.assigns[:current_org] do
      %{id: _} = org -> {:ok, org}
      _none -> {:error, 500, "no organization resolved"}
    end
  end

  # 3. Actor: a service account named by configuration.
  defp fetch_actor(actor_id) do
    case KilnCMS.Accounts.get_user(actor_id, authorize?: false) do
      {:ok, user} -> {:ok, user}
      _error -> {:error, 503, "webhook actor not found"}
    end
  end

  # Read, then write, both as the actor and in the tenant. Idempotent on the
  # provider's event id, so a redelivery finds the first delivery's draft.
  defp record(conn, %{"id" => id, "title" => title}, actor, org) do
    slug = "evt-" <> String.downcase(String.replace(id, ~r/[^A-Za-z0-9]+/, "-"))
    opts = [actor: actor, tenant: org]

    case KilnCMS.CMS.list_posts(Keyword.put(opts, :query, filter: [slug: slug])) do
      {:ok, [%{id: post_id}]} -> send_resp(conn, 200, post_id)
      {:ok, []} -> create(conn, %{title: title, slug: slug}, opts)
      {:error, error} -> error_resp(conn, error)
    end
  end

  defp create(conn, attrs, opts) do
    case KilnCMS.CMS.create_post(attrs, opts) do
      {:ok, post} -> send_resp(conn, 201, post.id)
      {:error, error} -> error_resp(conn, error)
    end
  end

  # A policy refusal is the actor lacking authority in this tenant: 403.
  defp error_resp(conn, %{__struct__: Ash.Error.Forbidden}), do: send_resp(conn, 403, "forbidden")
  defp error_resp(conn, _other), do: send_resp(conn, 422, "could not record the event")
end
```

(`config/0` reads the secret and the actor id from the plugin's own application
environment and answers `503` when either is missing, so an unconfigured hook
refuses instead of accepting anyone; `decode/1` parses the body and answers
`422` for a payload without the fields it needs.)

What the actor can do is whatever its membership of the request's org allows.
The same service account posting to a host of an org it does not belong to is
refused with `403`, and nothing is written, which is the point of passing both
`actor:` and `tenant:`. A service account is a normal user, so grant it the
least role the hook needs, in only the orgs it serves.

This is `KilnDepFixture.HookPlug`'s `:webhook` action in
`sdk/fixtures/dep_plugin`, exercised through the real router in
`test/kiln_cms_web/plugin_plug_routes_test.exs`: a signed delivery on a
non-default org host, a redelivery, a wrong, missing or re-serialised
signature, the wrong tenant, and an unconfigured hook.

#### Plugin console pages when a temporary role ends

A LiveView mounted by `admin_routes/0` or `editor_routes/0` is checked again
when the [temporary role](account-administration.md#temporary-roles) it was
opened with ends (`KilnCMSWeb.RoleExpiry`, since Kiln 1.18). You do nothing to
get this. If the reader's own role can't open the route, the page leaves for the
access-denied page. If it can, the page's process ends and the browser mounts it
afresh at the same URL, so everything in `mount/3` is read as the remaining
role. A form with an `id` and a `phx-change` is sent back to the new process as
the browser shows it; any other unsaved state is gone.

`public_routes/0` pages are not covered. Components must use
`use KilnCMSWeb, :live_component`, not `use Phoenix.LiveComponent`: that is what
stops a component's own events once the role has ended.

These are core modules, so this applies to an overlay plugin. `KilnCMSWeb.*` is
**Internal** in the [overlay contract](overlay-contract.md): check these calls
when you upgrade.

##### Require a platform admin

The admin routes admit any admin of the site. A page that shows or changes
something of the whole installation checks for a platform admin in `mount/3`,
and declares the hook so that it also closes when a temporary platform role
ends for someone who stays an admin of the site:

```elixir
defmodule MyPlugin.InstanceLive do
  use KilnCMSWeb, :live_view

  on_mount {KilnCMSWeb.RoleExpiry, :platform}

  def mount(_params, _session, socket) do
    if KilnCMSWeb.LiveUserAuth.platform_admin?(socket),
      do: {:ok, load(socket)},
      else: {:ok, push_navigate(socket, to: KilnCMSWeb.AccessDenied.path(:platform))}
  end
end
```

The hook refuses nobody by itself. Without the check in `mount/3`, a site admin
opens the page. `:platform` is the only argument the hook takes; a page that
needs only the role its route asks for needs no hook.

##### Keep unsaved text on the page

A page whose process holds text the browser can't send back can stay open.
Implement the optional callback `role_ended/1`. `:current_user` is already the
account without the ended role; read what is open again as that account:

```elixir
@behaviour KilnCMSWeb.RoleExpiry

@impl KilnCMSWeb.RoleExpiry
def role_ended(socket) do
  %{note: note, current_user: actor, current_org: org} = socket.assigns

  case KilnCMSWeb.RoleExpiry.reread(fn ->
         MyPlugin.Notes.get_note(note.id, actor: actor, tenant: org)
       end) do
    {:ok, _note} -> {:ok, assign(socket, :actor, actor)}
    :undecided -> :undecided
    {:error, _refused} -> {:leave, :editor}
  end
end
```

| Return | What happens |
|---|---|
| `{:ok, socket}` | The page stays open. Bring every assign the ended role decided up to date first, and pass the new `:current_user` to your components. A read is not enough if the page writes: check that the person may still do that too |
| `:rejoin` | The page is mounted afresh, as without the callback |
| `{:leave, needs}` | The page goes to access denied. `needs` is `:editor`, `:admin`, `:platform` or `{:type, name}` |
| `:undecided` | Nobody can say yet. The page keeps what it has, takes nothing in, and is asked again every few seconds |

`reread/1` runs the read a second time if it failed, and answers `:undecided`
when it failed twice. A refusal or a missing record is an answer, and comes back
as it is.

**While the page waits**, the reader sees *We can't check your access right now.
Nothing is being saved until we can, so keep this page open.* Messages are kept
and arrive afterwards. Events and async results are dropped. After ten minutes
the page mounts afresh.

If the browser can send everything on screen in one event, name that event in
the optional callback `resend_event/1`; the wait is then one minute. Your
client hook listens for `kiln:undecided` and, when its `send_again` is true,
pushes that event. Other events the page drops are answered with
`%{taken: false}`. Once the page has dropped one, only the event you name lets
it go on, so the hook must always send it. Return `nil` when there is nothing
to send again.

```elixir
@impl KilnCMSWeb.RoleExpiry
def resend_event(_socket), do: "recover_note"
```

```js
this.handleEvent("kiln:undecided", ({send_again}) => {
  if (send_again) this.pushEvent("recover_note", {text: this.el.value})
})
```

A page waits in the same way, but without a limit, while the server can't tell
whether the session has been idle too long. Async results then arrive with the
messages, and the last patch is made up for. If the session is over, the page
goes to sign-in. If it ended by going idle, a page that autosaves can store what
it already had first, with the optional callback `save_taken_in/1` of
`KilnCMSWeb.PageHold`. Write as the `:current_user` it is given, which has just
been read again. After any other end the callback is not called.

A page also waits, without a limit, when one of its own callbacks can't read
what the person may do. This works for every LiveView and LiveComponent built
with `use KilnCMSWeb, :live_view` or `:live_component`, as long as the callback
lets the error through: if you rescue errors broadly, pass them to
`KilnCMSWeb.AccessHold.raise_unreadable/1` first. Messages and async results run
again afterwards. A click does not; the reader is told to check whether it went
through.

##### Finish an upload that ends late

An upload's progress callback runs even after the role has ended. If it writes,
ask `ended?/0` first and send the work to the page as a message, which arrives
only if the person may stay:

```elixir
defp handle_progress(:files, entry, socket) do
  cond do
    not entry.done? ->
      {:noreply, socket}

    KilnCMSWeb.RoleExpiry.ended?() ->
      send(self(), {:upload_done, entry.ref})
      {:noreply, socket}

    true ->
      {:noreply, store(socket, entry)}
  end
end

def handle_info({:upload_done, ref}, socket) do
  case Enum.find(socket.assigns.uploads.files.entries, &(&1.ref == ref)) do
    nil -> {:noreply, socket}
    entry -> {:noreply, store(socket, entry)}
  end
end
```

A component's `update/2` runs too, so one that writes there asks the same.

#### Human-verification providers (#2249)

The operator's sign-in, registration and form checks
([human-verification.md](human-verification.md)) are drawn by one provider:
Turnstile and reCAPTCHA v2 are built in, and a plugin can add another with
`challenge_providers/0` (`kiln_plugin` 1.4; require `{:kiln_plugin, "~> 1.4"}`).
It works from a Mix dependency: the contract, `Kiln.Challenge.Provider`, is
in the SDK, and the provider reaches its verification endpoint through a
`:post` function the core hands it, so it needs no HTTP client.

```elixir
# The plugin's entry module
@impl Kiln.Plugin
def challenge_providers, do: [MyCaptcha.Provider]
```

```elixir
defmodule MyCaptcha.Provider do
  use Kiln.Challenge.Provider

  @origin "https://captcha.example.com"

  @impl Kiln.Challenge.Provider
  def id, do: "my_captcha"

  @impl Kiln.Challenge.Provider
  def label, do: "My Captcha"

  # Read once per node, never per request: return constants.
  @impl Kiln.Challenge.Provider
  def widget,
    do: %{
      script_url: @origin <> "/v1/api.js?render=explicit",
      global: "myCaptcha",
      action_option: "action",
      response_field: "my-captcha-response"
    }

  @impl Kiln.Challenge.Provider
  def csp_sources, do: %{script_src: [@origin <> "/v1/"], frame_src: [@origin], connect_src: []}

  @impl Kiln.Challenge.Provider
  def verify(token, opts) do
    post = Keyword.fetch!(opts, :post)

    case post.(@origin <> "/v1/verify", [{"secret", opts[:secret]}, {"response", token}]) do
      {:ok, %{status: 200, body: body}} -> judge(Jason.decode(body))
      {:ok, %{status: status}} when status == 429 or status >= 500 ->
        {:error, {:unavailable, :http_status}}
      {:ok, _refused} -> {:error, :invalid}
      {:error, :timeout} -> {:error, {:unavailable, :timeout}}
      {:error, _transport} -> {:error, {:unavailable, :transport}}
    end
  end

  # Report where the token was solved; the core decides whether that counts.
  defp judge({:ok, %{"success" => true} = answer}),
    do: {:ok, %{hostname: answer["hostname"], action: answer["action"]}}

  defp judge({:ok, %{"success" => false}}), do: {:error, :invalid}
  defp judge(_not_json), do: {:error, {:unavailable, :malformed_response}}
end
```

(`judge/1` decodes with Jason, which the plugin then depends on; any JSON
library will do.) `sdk/fixtures/dep_plugin` has a worked provider,
`KilnDepFixture.ChallengeProvider`, which the core's suite resolves and
verifies through the real transport.

What the core does with it:

- **Nothing until it is named.** The operator selects a provider with
  `CHALLENGE_PROVIDER=<id>`. The id is a lowercase letter, then up to 31 of
  `a-z`, `0-9` and `_`. A built-in's id (`turnstile`, `recaptcha`) always
  means the built-in, and two plugins should not share an id. While your
  provider is named, a site admin may also pick it, with the site's own keys,
  for that site's forms
  ([A site's own keys](human-verification.md#a-sites-own-keys)). `verify/2`
  is then given that site's secret.
- **Checked once, then used as data.** The first time the named provider is
  needed on a node, the core runs `Kiln.Challenge.Provider.conformance/1`
  and memoises the result. Pages read only that: `id/0`, `label/0`,
  `widget/0` and `csp_sources/0` are never called on a request, so they must
  return constants. A provider that fails the check, or raises, leaves human
  verification **off** with a boot warning. Assert it in your own tests:
  `assert Kiln.Challenge.Provider.conformance(MyCaptcha.Provider) == :ok`.
- **The page policy.** `csp_sources/0` is added to the sign-in pages' policy
  and to every response that draws a form's widget, only while a check can
  be shown. Each source must be `https://host[:port][/path]` (no wildcards,
  keywords or quotes), and `script_url` must be covered by one of the
  `script_src` entries. Keep them as narrow as the widget allows: path-scope
  them when you can.
- **The browser half is data.** The core's own `Challenge` hook draws every
  provider the same way (`render(element, options)` on `global`), steered by
  `widget/0`'s `render_options`, `action_option`, `onload_param` and
  `interactive`. Headless front ends get the same fields from the API
  ([api.md](api.md#draw-the-widget-in-your-own-front-end)). The moduledoc of
  `Kiln.Challenge.Provider` describes every key.
- **The core enforces your claims.** Return `{:ok, %{hostname: ..., action:
  ...}}` with what your service reported. The core refuses a missing or
  foreign hostname while hostnames are checked (the default), and an action
  that is present and differs. A refusal must be one of `:invalid`,
  `:expired`, `:hostname_mismatch` or `:action_mismatch`; anything else,
  `:missing` and `:malformed` included, is read as `:invalid`. Report
  `{:unavailable, reason}` only when your service really could not answer:
  that is the one answer that can let a sign-in through, within the core's
  bounds.
- **Tell a refused secret from a refused token.** When your service says that
  the secret key itself is wrong, answer `{:error, {:unavailable,
  :not_configured}}`, not `:invalid`. With a site's own keys (KilnCMS 1.19)
  the form's entries are then held in Spam and the site's admins get the
  [security alert](human-verification.md#get-your-forms-working-again-after-the-alert)
  that names the cause. With `:invalid`, every visitor is told that they
  didn't pass, and nobody hears why.
- **Send every request with `:post`.** That is how the core can tell a
  problem on its own server (no free request slot, a failed lookup, no socket)
  from your service failing, whichever `:unavailable` reason you return. It
  doesn't count a request sent any other way. If your check's process exits as
  `:shutdown`, `{:shutdown, _}`, `:killed` or `:noproc`, the core counts that
  as a problem on its own server too (`busy`, or
  `too_many_outbound_requests` if the check waited for a slot). So catch the
  exits of processes your check calls, and don't link it to one that can stop,
  or a real outage can be refused as a problem on Kiln's own server. See
  [When this server cannot run the check](human-verification.md#when-this-server-cannot-run-the-check).
- **Logs.** If your widget's own markup posts the token under a field
  (`response_field`), the core reads it as a fallback on form submissions
  and scrubs it from Sentry. It cannot add it to Phoenix's request-log
  filter at run time, so the operator gets a boot warning to add it; say so
  in your plugin's README.
- **Before deploying.** `mix kiln.plugins.doctor` runs the conformance check
  on every installed provider, flags an id that collides with a built-in or
  another plugin's, and, with `CHALLENGE_PROVIDER` set in its environment,
  checks that some installed provider answers to it. `mix kiln.plugins.list`
  and the System page count each plugin's providers.

A plugin built against `kiln_plugin` older than 1.4 has no
`challenge_providers/0`; the core treats it as declaring none.

#### Security posture checks (#2252)

The console's [Security posture](security-posture.md) page runs the core's
own checks and every plugin's `security_checks/0` (`kiln_plugin` 1.4; require
`{:kiln_plugin, "~> 1.4"}`). It works from a Mix dependency: the contract,
`Kiln.Security.Check`, is in the SDK, and a check is handed everything it may
use in a `Kiln.Security.Check.Context` (the site, the build environment, the
clock and the reader's locale; no actor).

```elixir
# The plugin's entry module
@impl Kiln.Plugin
def security_checks, do: [MyPlugin.WebhookSecretCheck]
```

Each check runs in its own process under its own deadline (`timeout/0`,
default one second, held to at most five): one that crashes, overruns or
answers something other than a result shows as "could not run", never as a
pass. Ids under `core.` are reserved, and of two plugins answering to one id
the first registered wins; `mix kiln.plugins.doctor` reports both, and
`mix kiln.plugins.list` counts each plugin's checks. A check's `facts` must
never carry a secret or a person's address. A plugin built against
`kiln_plugin` older than 1.4 has no `security_checks/0`; the core treats it
as declaring none.

#### Backup destinations (#2220)

In-app backups copy their files to `BACKUP_DIR`, to `BACKUP_RCLONE_REMOTE`,
and to every destination a platform admin adds on the Backups page's
**Destinations** tab ([Send backups to several destinations](backups.md#send-backups-to-several-destinations)).
Kiln's own kinds are a directory on the server, a named rclone remote, an
S3-compatible bucket
([Back up to S3-compatible storage](backups.md#back-up-to-s3-compatible-storage)),
an SFTP server
([Back up to an SFTP server](backups.md#back-up-to-an-sftp-server)) and a
WebDAV server
([Back up to a WebDAV server](backups.md#back-up-to-a-webdav-server)). A
plugin adds another store from its entry module, with
`backup_destinations/0` (`kiln_plugin` 1.5; require
`{:kiln_plugin, "~> 1.5"}`). It works from a Mix dependency: the contract,
`Kiln.BackupDestination`, is in the SDK.

```elixir
# The plugin's entry module
@impl Kiln.Plugin
def backup_destinations, do: [MyPlugin.BackupDestination]
```

```elixir
defmodule MyPlugin.BackupDestination do
  use Kiln.BackupDestination

  alias Kiln.BackupDestination.Config

  @impl Kiln.BackupDestination
  def kind, do: "my_store"

  @impl Kiln.BackupDestination
  def label, do: "My store"

  @impl Kiln.BackupDestination
  def fields do
    [
      %{name: "bucket", type: :string, required?: true, help: "The bucket backups go to."},
      %{name: "api_key", type: :secret, required?: true, help: nil}
    ]
  end

  @impl Kiln.BackupDestination
  def validate(%Config{settings: %{"bucket" => bucket}}) when bucket != "", do: :ok
  def validate(%Config{}), do: {:error, "the bucket is missing"}

  # test/1, put/3, list/1, get/3, delete/2 and describe/1 talk to the store,
  # reading the key from config.secrets["api_key"].

  @impl Kiln.BackupDestination
  def supports, do: [:list, :delete]
end
```

Installing it changes nothing until a platform admin adds a destination of
its kind: the tab offers **My store** beside Kiln's own, and builds the form
from `fields/0`, labelling each field by its name. A `:secret` field is a
password input, stored vault-encrypted in the destination's row, decrypted
only just before a call, and never shown again.
`sdk/fixtures/dep_plugin/lib/kiln_dep_fixture/backup_destination.ex` is a
complete, CI-compiled adapter that writes to a directory.

What the core holds an adapter to:

- **Every call runs in its own process, bounded in time.** A raise, a throw,
  an exit or a call that runs past its bound is that destination's failure,
  never the backup's. The bound is what is left of the backup step's run
  time (30 seconds for a Test, and for `validate/1` on Save). Do the work in
  the calling process or in processes linked to it, so a Cancel or a
  timeout stops it, and keep secrets out of the arguments and state of any
  process you spawn: crash reports log both.
- **`put/3` must not leave a partial file under its real name.** A call can
  be killed at any point; upload under a temporary name and rename, or use
  the store's atomic upload. Files go to `<subdir>/<name>` (`db` or
  `media`), so a restore finds them where `BACKUP_DIR` keeps them.
- **Error text is shown to the admin**, after the core removes the
  destination's secret values from it. That is a backstop: never put a
  secret in an error, a log line or `describe/1`. Answer with a sentence the
  admin can act on, `{:error, "the bucket is gone"}`: since KilnCMS 1.19 only
  the kind of any other reason, and of anything raised, is kept (*What Kiln
  keeps of a plugin's error* in
  [the catalog section](#2a-catalog-of-vetted-distributable-plugins)).
- **Retention runs only when `supports/0` lists `:list` and `:delete`**
  (`use Kiln.BackupDestination` defaults it to `[]`), and deletes only files
  that an in-app backup of this server's backup directory (its
  `.kiln-dir-id`), or of a directory a platform admin adopted for the
  destination, recorded sending there
  ([Adopt another backup directory](backups.md#adopt-another-backup-directory),
  [ADR 0064](decisions/0064-retention-on-a-backup-destination-deletes-only-what-this-installation-sent-there.md)).
  So `delete/2` is never handed a file another installation sharing the
  store sent there. Kiln can't compare a plugin's store with
  `BACKUP_RCLONE_REMOTE`: while that is set, retention on a plugin's
  destination is skipped. Unless the adapter implements `location/1`
  ([below](#where-a-backup-destination-writes)), Kiln can't tell where its
  destinations write at all, so two of them on one place aren't refused.
- **`kind/0` is stored on every destination of the adapter**, so it never
  changes once released: lowercase letters, digits and `_`, at most 32
  characters. `local`, `rclone`, `s3`, `sftp` and `webdav` are Kiln's
  (`sftp` since KilnCMS 1.12, `webdav` since KilnCMS 1.16: rows a plugin
  saved under that kind are read by Kiln's own adapter from then on, and
  must be added again), and of two modules declaring
  one kind the first registered wins. `mix kiln.plugins.doctor` reports a
  module that doesn't implement the behaviour, an unusable kind, and a kind
  that is taken; `mix kiln.plugins.list` counts each plugin's backup
  destinations. A destination whose plugin was removed stays listed, and
  each backup records it failed until it is deleted or disabled.
- **`backup_destinations/0`, `kind/0`, `label/0`, `fields/0` and
  `supports/0` must answer at once** (#4043). Kiln asks every adapter at the
  same time, each callback in a process of its own that is killed after a
  second, once for each page, save or backup destination, and again after a
  destination's files are sent, before anything there is deleted. So answer
  from constants: no network, no disk, no call to a process that may be busy.
  An answer that doesn't come in time, a crash or an answer of the wrong
  shape is never read as "no":

  | Missing | What Kiln does until it answers |
  |---|---|
  | `supports/0` | Backups are still sent, whole rather than resumed. Nothing there is listed, aborted or deleted, and the run and the Destinations tab say why |
  | `fields/0` | Adding a destination, changing its settings or credentials and enabling it are refused. Renaming, disabling and turning pruning off still work |
  | `label/0` | The kind is shown in its place |
  | `kind/0`, or the plugin's `backup_destinations/0` (or an entry in it that is no adapter) | Nothing is sent to, pruned from or saved for this adapter's destinations: a backup tries again, then that destination fails. Every adapter registered after it may have the same kind, so its destinations aren't pruned either and, after a timeout, aren't sent to or saved |

  An adapter without `supports/0` is one that supports nothing, as before.
- **What `put/3` answers decides what Kiln does next** (`kiln_plugin`
  1.5). `:ok` once the whole file is stored. `{:ok, :already_present}` when
  the destination already holds this very file, same size and SHA-256, and
  nothing was sent: Kiln records it as sent. Answer it only when the store
  can vouch for the content, never for a name alone. `{:error, {:permanent,
  message}}` when no retry fixes it (the bucket is gone, the key is revoked):
  the destination fails at once instead of on the backup's last attempt.
  Any other `{:error, reason}` is retried. Any other `{:ok, _}` is that
  file's error ("`<module>.put/3` returned an unexpected value").
- **`opts[:deadline]` comes with every `put/3`**: the
  `System.monotonic_time(:millisecond)` instant the call must be done by.
  Kiln kills the call there anyway; an adapter that watches it can stop
  cleanly first. Ignore any option you don't know: later releases may add
  some.

<a id="where-a-backup-destination-writes"></a>

##### Where a backup destination writes

An adapter can tell Kiln where a destination writes by implementing the
optional `location/1` (`kiln_plugin` 1.8; require `{:kiln_plugin, "~> 1.8"}`;
KilnCMS 1.16). It answers `{:ok, {namespace, segments}}`: a string naming
the store (everything but the path, normalized so one store always reads
the same) and the path inside it as a list of folders. Or `:unknown`, when
the settings don't say.

```elixir
@impl Kiln.BackupDestination
def location(%Config{settings: %{"endpoint" => endpoint, "bucket" => bucket} = settings}) do
  %URI{host: host, port: port} = URI.parse(endpoint)
  segments = String.split(settings["prefix"] || "", "/", trim: true)
  {:ok, {"#{String.downcase(host || "")}:#{port}/#{bucket}", segments}}
end

def location(%Config{}), do: :unknown
```

With it, Kiln compares the destinations of your kind:

- a new destination that is, contains or sits inside another one (same
  namespace, one segment list starting with the other) is refused;
- an edit that would move a destination is refused. A destination saved
  before your adapter had `location/1` is held from its first edit, and an
  edit that makes a destination tell where it writes for the first time is
  checked for overlap as a new one;
- retention is skipped on a destination another one of your kind
  overlaps, and while a destination of **another plugin's** kind, or one of
  yours that answers `:unknown`, is stored.

The last point means **adding `location/1` can turn off pruning that runs
today** on a site with two plugins' destinations: without it, your
destinations are pruned whenever `BACKUP_RCLONE_REMOTE` is unset. Kiln's own
destinations never block yours, nor yours theirs.

`location/1` gets the settings only (`config.secrets` is empty) and is asked
on saves, on the Destinations tab and before each prune, so keep it pure: no
network, no disk, never a secret in the answer. Kiln asks all the stored
destinations at once, each in a process of its own, and waits one second for
the lot (#3864). An answer that doesn't come in time is not `:unknown`: the
destination, and any other plugin's destination beside it, isn't pruned on
that pass, and a save that needs the answer is refused.
A raise, a throw, an exit or an answer of another shape counts as
`:unknown`. While the stored settings answer `:unknown`, any edit is let
through and can move the destination, so answer `:unknown` only when the
settings really don't say where it writes. An edit from settings that tell to
ones that answer `:unknown` is refused (#3864). The
key Kiln records sends under stays a fingerprint of the settings, so adding
or changing `location/1` in an upgrade never makes Kiln send a backup
again.

<a id="resumable-uploads-in-a-backup-destination"></a>

##### Resumable uploads in a backup destination

An adapter for a store with multipart or chunked uploads can let an
interrupted upload continue on the next attempt instead of starting over
([Resumable uploads](backups.md#resumable-uploads) has what the operator
sees). It opts in by declaring `:resume` in `supports/0` and implementing
`abort_upload/3`. Both are needed: an adapter that declares `:resume` without
`abort_upload/3` is never resumed, and `mix kiln.plugins.doctor` reports
"declares :resume in supports/0 but does not implement abort_upload/3, so
its uploads are never resumed".

Each `put/3` then gets a `Kiln.BackupDestination.Resume` in
`opts[:resume]`:

- `resume.checkpoint` is what the adapter last saved for this file on this
  destination, or `nil` for a fresh start. It comes back with **string
  keys**, whatever keys it was saved with. Kiln hands it back only for the
  same file (same size and SHA-256); a changed file starts afresh, and Kiln
  aborts its old upload through `abort_upload/3`.
- `resume.attempt` is how many attempts have worked on this upload, from 1.
- `resume.save.(checkpoint)` records progress. Call it **right after
  creating the store upload**, before sending any data, so the upload can be
  found and aborted later, and again after each part the store
  acknowledges. It runs in the adapter's process and writes to Kiln's
  database.
- A checkpoint is a map that survives a JSON round trip, at most 8 KiB
  encoded. **Never put a secret in it**: it is stored in the clear. An upload
  id, part numbers and their store tags are what it is for. An optional
  `bytes_done` key, a non-negative integer, is how far the upload got; the
  run's log reports it when a later attempt resumes ("Resumed … at 512 of
  2048 bytes").
- When `save` answers `{:error, :superseded}`, a newer attempt owns the
  upload: stop at once and return `{:error, :superseded}`. If this very call
  created the store upload, abort it yourself first; one it resumed is the
  newer attempt's. On any other `{:error, reason}` from `save`, stop and
  return it.
- Trust nothing in a checkpoint the store doesn't confirm: ask the store
  which parts it holds before sending only the rest, and start over when
  they don't match.

`abort_upload(config, %{subdir: subdir, name: name, checkpoint: checkpoint},
opts)` frees what the store keeps of an upload. An upload the store no
longer knows is `:ok`. `opts` carries `:deadline`. Kiln calls it when an
upload failed permanently, when its file changed, when the file turned out
to be on the destination already while an upload of it was under way, and
from the sweep for an upload abandoned or untouched for four days. It never
calls it for a transient failure or a timeout.

A sketch, for a store client `MyStore` with multipart uploads (its
functions are this example's, not Kiln's):

```elixir
@impl Kiln.BackupDestination
def supports, do: [:list, :delete, :resume]

@impl Kiln.BackupDestination
def put(config, file, opts) do
  resume = Keyword.fetch!(opts, :resume)

  case resume.checkpoint do
    %{"upload_id" => id, "parts" => parts} ->
      # Only what the store confirms counts.
      case MyStore.list_parts(config, id) do
        {:ok, ^parts} -> send_parts(config, file, resume, id, parts, false)
        _gone_or_different -> start(config, file, resume)
      end

    nil ->
      start(config, file, resume)
  end
end

defp start(config, file, resume) do
  with {:ok, id} <- MyStore.create_upload(config, file.subdir, file.name) do
    case resume.save.(%{upload_id: id, parts: [], bytes_done: 0}) do
      :ok -> send_parts(config, file, resume, id, [], true)
      {:error, _reason} = error -> stop(config, id, true, error)
    end
  end
end

# Sends the parts after `done`, saving after each one the store
# acknowledged, then completes the upload (`:ok`).
defp send_parts(config, file, resume, id, done, fresh?) do
  file.path
  |> MyStore.parts(skip: length(done))
  |> Enum.reduce_while({:ok, done}, fn part, {:ok, parts} ->
    with {:ok, tag} <- MyStore.upload_part(config, id, part),
         parts = parts ++ [tag],
         :ok <- resume.save.(%{upload_id: id, parts: parts, bytes_done: part.end_byte}) do
      {:cont, {:ok, parts}}
    else
      {:error, _reason} = error -> {:halt, error}
    end
  end)
  |> case do
    {:ok, _parts} -> MyStore.complete_upload(config, id)
    {:error, _reason} = error -> stop(config, id, fresh?, error)
  end
end

# A store upload this call created is this call's to abort.
defp stop(config, id, true = _fresh?, {:error, :superseded} = error) do
  _ = MyStore.abort_upload(config, id)
  error
end

defp stop(_config, _id, _fresh?, error), do: error

@impl Kiln.BackupDestination
def abort_upload(config, %{checkpoint: %{"upload_id" => id}}, _opts) do
  case MyStore.abort_upload(config, id) do
    :ok -> :ok
    {:error, :no_such_upload} -> :ok
    {:error, _reason} = error -> error
  end
end

def abort_upload(_config, _upload, _opts), do: :ok
```

`test/support/backup_destinations.ex` in the KilnCMS repository has a
complete resumable adapter (`ResumableFake`) that the core's tests drive
through the whole backup chain.
Kiln's own S3 destination, `KilnCMS.Backups.Destination.S3`, is a
production adapter that resumes: its checkpoint keeps the store's upload
id, the parts done and a sha256 over their `(number, ETag, size)`, which
`ListParts` must reproduce before it trusts the checkpoint.

Cron (`scripts/backup.sh`) never sends to a plugin's destination. A plugin
built against `kiln_plugin` older than 1.5 has no `backup_destinations/0`;
the core treats it as declaring none.

<a id="staging-scrub"></a>

#### Staging scrub (`staging_scrub/0`, #2975)

When an operator clones production into staging, `mix kiln.staging.scrub`
removes personal data from every core table
([staging-environments.md](staging-environments.md#plugin-tables)). It cannot
know what a plugin's own tables hold, so the plugin says, in
`staging_scrub/0` (`kiln_plugin` 1.5; require `{:kiln_plugin, "~> 1.5"}`).
**A table the plugin leaves out stops the scrub**, with nothing changed,
until it is declared
([ADR 0073](decisions/0073-every-table-reaching-a-staging-clone-is-scrubbed-or-kept-with-a-reason.md)).

This is for overlays only. The tables in question are those of the Ash
domains in `domains/0`, and a dependency plugin can't have any (its domains
would need the core's repo), so it leaves the default `[]`.

**Declare every table your domains own.** Starting from an overlay plugin
whose `domains/0` lists a domain with AshPostgres resources:

1. List each resource in `staging_scrub/0` on the plugin's entry module, as
   one of three entries:
   - `{:purge, Resource}` deletes every row. Use it for anything about
     people that staging doesn't need: bookings, messages, logs.
   - `{:rewrite, Resource, set: [attribute: value, ...]}` keeps the rows and
     sets each attribute to the value on every row (`nil` clears it). Use it
     when staging needs the rows but not who they were about.
   - `{:keep, Resource, "reason"}` keeps the rows as they are. The reason
     says why a production clone may hold them, and must not be blank.

   ```elixir
   # projects/bookings/plugin.ex
   @impl Kiln.Plugin
   def domains, do: [Bookings.Catalog]

   @impl Kiln.Plugin
   def staging_scrub,
     do: [
       {:purge, Bookings.Catalog.Note},
       {:rewrite, Bookings.Catalog.Booking, set: [email: nil, name: "Scrubbed guest", guests: 0]},
       {:purge, Bookings.Catalog.Booking.Version},
       {:keep, Bookings.Catalog.Venue, "venue opening hours, no visitors"}
     ]
   ```

   A resource with AshPaperTrail has a version resource (`Booking.Version`
   above) on a table of its own, holding every past value. Declare it too:
   a rewrite of `Booking` alone leaves the cleared addresses in its history.
2. Leave out the content types. A content type's table, its version table
   and a graduated join table are kept without an entry, unless a column
   name or type looks personal (`email`, `ip`, `phone`, `user_agent`,
   `contact`, an `inet` column, …): then the table needs an entry like any
   other.
3. Run `mix kiln.plugins.doctor`. It fails on an entry it can't use and
   notes each table still undeclared:
   `note: no staging_scrub/0 entry for bookings: Bookings.Catalog.Guest (table guests). mix kiln.staging.scrub refuses to run while the table exists: …`.
   When it prints `plugin(s) OK` with no note about your tables, every one
   is declared.
4. Add a test, so the next table you add can't slip past. It needs no
   database:

   ```elixir
   # projects/bookings/test/staging_scrub_test.exs
   defmodule Bookings.StagingScrubTest do
     use ExUnit.Case, async: true

     test "every table is declared for the staging scrub" do
       assert :ok = KilnCMS.Staging.PluginScrub.assert_covered!(Bookings.Plugin)
     end
   end
   ```

   `KilnCMS.Staging.PluginScrub.assert_covered!/2` raises listing every
   unusable entry and every undeclared table of that plugin.

What a rewrite can't change. Each value must cast to the attribute's type,
and `nil` is refused where the attribute doesn't allow it. These columns
can't be rewritten at all, because one value on every row would collide or
point at nothing; purge the table instead:

- the primary key;
- an attribute in an identity;
- the tenant attribute;
- the source attribute of a `belongs_to`;
- a column the database generates, and any column a unique index covers,
  unless the value is `nil`.

A resource with `:context` multitenancy (a schema per tenant) can't be
scrubbed at all, and is refused wherever it is.

The doctor and `assert_covered!/2` read your code, not a database, so they
can't see unique indexes, generated columns, `NOT NULL` or `CHECK`
constraints, or foreign keys. The scrub checks the first three and the
foreign keys against the clone before it changes anything. It refuses a kept
or rewritten table whose `ON DELETE RESTRICT` / `NO ACTION` key points at a
table the scrub empties, and a purge listed before the purge of a table
that references it: put the child's `{:purge, …}` first. A `CHECK`
constraint or a trigger can still fail a step; the plugin steps run first,
in one transaction, so that rolls them back with no core table touched.

What can go wrong when the scrub runs:

- **`Refusing to scrub: these tables of installed plugins and of the overlay have no staging_scrub/0 entry`**:
  each line under it names a plugin, a resource and its table. Add an
  entry for each.
- **`(no plugin): … No plugin's domains/0 claims its domain`**: the domain is
  in `:ash_domains` but no plugin lists it. Move it into a plugin's
  `domains/0` and declare its tables there.
- **`Refusing to scrub: these staging_scrub/0 declarations are not usable`**:
  an entry of the wrong shape, a core table (`is the core table …`), a
  resource of another plugin or of no plugin's domains
  (`is not a resource of …'s domains/0`), a rewrite of a primary key, an
  identity, the tenant or a `belongs_to` attribute (`cannot be rewritten:
  it is the primary key; purge the table instead`), a value that doesn't
  cast, a blank keep reason, a table declared twice, a `:context`
  multitenant resource, or a callback that raised or returned something
  other than a list.
- **`Refusing to scrub: a rewrite would break a database constraint`**: a
  generated column, a non-`nil` value under a unique index, or `nil` on a
  `NOT NULL` column.
- **`Refusing to scrub: a foreign key would stop the scrub half-way`**: the
  message names the key and the fix, either an order of purges or
  `ON DELETE CASCADE` / `SET NULL`.

A plugin built against `kiln_plugin` older than 1.5 has no
`staging_scrub/0`; the core treats it as declaring nothing, so its tables,
if it has any, are undeclared. `Kiln.Plugins.manifests/0` counts each
plugin's purge, rewrite and keep entries.

### 2b. Catalog metadata (the "registry")

The registry is **cheap, declarative data carried by the plugin itself** — no
central service required for v1. Each plugin optionally declares:

| Field | Callback | Purpose |
|---|---|---|
| Name | `name/0` | Machine name (already required) |
| Version | `version/0` | Display/version pin (defaults to `nil`) |
| Summary | `summary/0` | One-line catalog description |
| Homepage | `homepage/0` | Repo / docs URL — **where screenshots, changelog and docs live** |

`Kiln.Plugins.manifests/0` collects these plus each plugin's *contribution
counts* (domains, blocks, field types, advisories, spam checks, image backends,
human-verification providers, security checks, backup destinations, staging
scrub entries by kind, nav items, admin, editor, public and plug routes,
queues, children) into plain maps — the data a catalog UI or `mix kiln.plugins.list`
renders. Screenshots and long-form docs deliberately live in the plugin's own
repository / README, **not** in the running node: the node carries a pointer
(`homepage/0`), not a media library.

**The curated index** — "which plugins are vetted" — is a governance artifact,
not a code feature: a docs table (or, later, a hosted static index) listing
approved plugins with their git coordinates (repository + tag) and homepage. Vetting is a
human review that a package is safe to compile in, exactly the bar core code
clears. This keeps the security property intact: nothing is "installed" until a
maintainer adds it to the build (a dependency line or a vendored `projects/`
directory) and re-releases.

**A hosted index** — that governance artifact, built out as a public catalog on
kilncms.dev with a submission path, a compile-and-`doctor` verification
pipeline and per-version compatibility data — is designed in
[Plugin registry on kilncms.dev](plugin-registry-plan.md) (#1447). It changes
nothing above: it distributes metadata and trust, never code, and is never in
the install path.

### 2c. What's already runtime-configurable without code

For the "extend a live instance *without a rebuild*" cases, Kiln already ships
the safe, data-driven answers — this is the real moat, because it delivers the
agility of a live marketplace while staying compile-time-safe:

- **Dynamic content types (D17).** Admins define a new content type and its
  fields from the UI, backed by the generic `Entry` resource — strings
  end-to-end, no runtime atoms or modules. This is the Directus/Strapi "create
  a collection live" capability *without* code loading.
- **Custom field types (`Kiln.FieldType`).** Plugin-contributed field types are
  compile-time code, but admins *select and configure* them per field at
  runtime in the fields admin (`/editor/fields`). A type declares `cast/2`
  plus how it edits: `input_type/0` + `input_attrs/1` for a single control, or
  `input_parts/1` for a **composite** value rendered as one labelled input per
  part and cast as a map. A part with `type: "select"` carries an
  `options: [{value, label}]` list (blank choice first), and any part may carry a
  translatable `help:` line shown under its control (a placeholder is not
  translatable). An optional `description/0` is shown under the type
  picker once an admin selects the type, next to the core types' own
  descriptions. A type that can be edited in more than one way (a number box
  or stars) lists those ways with the optional `widgets/1` (`kiln_plugin`
  1.4); admins then pick one per field under **Editor input**, and the type
  reads the pick back with `Kiln.FieldType.widget/2` (see "Offering a choice
  of editor input" under Plugins in
  [extending-content.md](extending-content.md), and
  [Choose how editors fill in a field](extending-content.md#choose-how-editors-fill-in-a-field)).
  The optional `graphql_kind/1` (`kiln_plugin` 1.4) names how the GraphQL API
  types the stored value (`:string`, `:int`, `:float`, `:boolean`, `:date`,
  `:datetime` or `:json`); a type without it is served as `:json`. So is one whose
  `graphql_kind/1` raises, and API filters that compare its value are then
  refused ([When it fails](extending-content.md#when-graphql_kind1-or-cast2-fails)).
  A scalar
  type can also opt into holding a **list** with the optional `multiple?/0`
  (`kiln_plugin` 1.6), and drop repeated items with `unique_items?/0`; the
  fields admin then offers **A list** for it, and `cast/2` runs once per
  item. Kiln reads both when it compiles. A list field whose type later
  stops taking lists keeps its stored lists, read-only. See
  [Let a plugin field type take a list](extending-content.md#let-a-plugin-field-type-take-a-list).

  A type that needs behaviour in the browser (an address type-ahead, a map
  picker) declares `input_hook/1` (#1918): the editor wraps its widget in an
  element carrying that `phx-hook`. The hook is a LiveView **colocated hook**
  in the type's own module, so it is bundled into the host's `app.js` at build
  time under a module-namespaced name — no runtime-loaded script, nothing new
  for the Content-Security-Policy. A hook that needs the server pushes
  `"kiln:field_event"`; the editor runs the type's `handle_input_event/3` in a
  task and answers with a `"kiln:field_reply"` push event, so API keys stay
  server-side and a slow lookup never blocks the editor. Hooks act on their own
  field's inputs and dispatch `input`; they do not see the form's changeset,
  and `cast/2` still validates what they fill in. `mix kiln.plugins.doctor`
  checks every named hook was actually bundled.

  Since 1.20 a plugin's type can also be a sub-field of a group's rows or of a
  flexible field's items, with the same inputs, hook and `cast/2`. Nothing
  declares it: every plugin type is offered there. The callbacks get the
  sub-field's own definition. The hook's element then carries the address of its
  cell in `data-field` (`locations/2/hours`) instead of the field's name, so
  send `dataset.field` back unchanged and don't parse it.

  Two implementations ship in-tree and are written against exactly this
  contract rather than special-cased in the host, so they double as reference
  examples: `KilnCMS.CMS.FieldTypes.Geolocation` (#428, composite) and
  `KilnCMS.CMS.FieldTypes.Computed` (#429, derived). Every in-tree type's name
  is reserved: since 1.9 that includes `email`, `telephone`, `color`,
  `slug`, `time`, `json`, `range`, `key_value` and `link`, since 1.11
  `address`, since 1.20 `business_hours`, and `geolocation`, `computed`,
  `datetime_range` and `recurrence` before them. The core types are reserved too, and 1.11 adds
  `flexible` to them (`KilnCMS.CMS.FieldTypes.reserved/0` lists both).
  `mix kiln.plugins.doctor` rejects a plugin that claims one ("field type
  :address collides with a built-in field type"), so a plugin or overlay
  type with one of the new names must be renamed, in its `name/0` and in any
  stored field definition, before upgrading.
- **Declarative editorial automation (#342).** "When X, do Y" rules are Oban-
  backed **data**, authored in the admin UI — the safe substitute for the
  "run this script on publish" hooks that other marketplaces sell.

A plugin author reaches for compile-time code only for genuinely new *behavior*
(a new block renderer, a new integration worker); everything schema- or
rule-shaped is data an operator changes without a deploy.

## 3. Scope for this change

- **Decision documented** (this file) and cross-linked from
  `docs/plugin-system-plan.md` §5.
- **Lightweight registry**, implemented here:
  - optional `version/0` / `summary/0` / `homepage/0` metadata on the
    `Kiln.Plugin` contract (defaults keep every existing plugin valid);
  - `Kiln.Plugins.manifests/0` — the plain-data registry view;
  - `mix kiln.plugins.list` — local discovery of installed plugins.
- **Explicitly out of scope, by design:** runtime loading of arbitrary plugin
  code; a hosted marketplace service (since designed as a *catalog* in
  [Plugin registry on kilncms.dev](plugin-registry-plan.md), #1447);
  screenshot/media hosting in-node.
- **Deferred to a future dedicated effort:** any true third-party runtime-code
  sandbox (WASM / out-of-process), per §1.

Issue #333 stays **open** as the tracking issue for that future effort.
