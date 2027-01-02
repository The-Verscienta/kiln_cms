defmodule KilnCMSWeb.RateLimit do
  @moduledoc """
  Per-client rate limits for API and auth endpoints (fixed windows).

  Two stores, chosen per bucket:

    * the **credential** buckets — `:auth`, `:register` and `:unlock`, the ones
      that bound guessing at a password, an account's creation or a shared
      passphrase — are counted in `KilnCMS.Accounts.ThrottleStore`, a Postgres
      table, so they hold across every node and survive a restart (#1619,
      threat-model residual 10). N nodes used to mean N budgets.
    * every other bucket is a **flood ceiling**, not a guessing bound, and stays
      in this node's ETS (Hammer). Over-admitting a flood ceiling by the node
      count costs capacity, not a secret, and these buckets sit in front of
      public delivery where a database round trip per request would be the
      flood's own amplifier.

  Both answer the same way: `check/3` returns `:allow` or `{:deny, ms}`.
  """

  use Hammer, backend: :ets

  import Bitwise

  alias KilnCMS.Accounts.ThrottleStore

  # Counted cluster-wide in `ThrottleStore` rather than in this node's ETS. See
  # the moduledoc; stored under `"ip:<bucket>"`.
  @shared_buckets [:auth, :register, :unlock]

  @default_limits %{
    # GraphQL documents per client address, over both transports: each `/gql`
    # request, each operation of a batched body
    # (`KilnCMSWeb.Plugs.GraphqlBatchLimit`), and each document sent over an
    # open `/ws/gql` connection (`KilnCMSWeb.GraphqlLimits.SocketDocumentBudget`).
    # A subscription's pushes are not charged.
    gql: {60, :timer.minutes(1)},
    api: {120, :timer.minutes(1)},
    # Doubled from the original 20/min (#747). A two-factor sign-in is *two*
    # requests through this bucket — `POST /sign-in` (or `/api/auth/sign_in`)
    # for the password, then `/sign-in/verify` (or `.../sign_in/verify`) for
    # the code — and every mistyped code costs another. 20/min was sized when
    # a sign-in was one request; 40 keeps the same "twenty sign-ins a minute
    # from one address" headroom now that a 2FA account spends two per attempt,
    # without changing what actually bounds credential guessing — that is the
    # per-account budget (`KilnCMS.Accounts.AccountThrottle`), not this one.
    # This bucket stays the *volume* bound rather than the guessing bound
    # precisely because it is per-IP and shared addresses (an office or CI
    # runner's egress NAT) are expected to collide on it — the per-account
    # budget is what has to hold up under that collision, same reasoning as
    # `:register`'s own bucket above.
    auth: {40, :timer.minutes(1)},
    # Account creation (#724). Its own bucket rather than a share of `:auth`,
    # so a burst of legitimate sign-ups from one office NAT cannot lock
    # *sign-in* for everyone behind it. Tighter in absolute terms because
    # registering is rarer and more expensive than attempting a sign-in: a
    # bcrypt hash and a confirmation mail per request.
    register: {5, :timer.minutes(1)},
    # Public HTML delivery — generous, just a flood/abuse ceiling per IP. This is
    # the BROWSER ceiling; other client classes (#2243, `KilnCMS.BotClass`) are
    # refused at a percentage of it (`KilnCMS.BotBudgets`), on the same
    # per-address counter, so switching user agents never earns more than the
    # highest single class ceiling.
    delivery: {300, :timer.minutes(1)},
    # Image transform requests (`/media/:id/t/…`), cached or not. One page can
    # hold dozens of images, each its own request, so this sits well above
    # `:delivery` — it is a flood ceiling, not the cost bound.
    media_transform: {1_200, :timer.minutes(1)},
    # Transform cache MISSES only — each one a decode, resize and encode. This
    # is the per-client cost bound; `KilnCMS.Media.TransformGate` is the
    # per-node one. A first view of an image-heavy page misses once per image,
    # and everything after is a storage read that never reaches this bucket.
    media_render: {120, :timer.minutes(1)},
    # Signed preview links — tight, to slow token enumeration / draft scraping.
    preview: {30, :timer.minutes(1)},
    # Headless draft mode (#1887): a JSON:API or fired-artifact read that
    # presents a preview token, charged on top of `:api`. Each one renders
    # live — no cache stands in front of a draft — and a front end's server
    # makes every reviewer's reads from one address, so it is sized for a few
    # people clicking through a draft rather than for `:preview`'s one link.
    preview_api: {120, :timer.minutes(1)},
    # Passphrase attempts against locked content (#496). Tighter than `:form`
    # and separate from `:auth`, because this is the one bucket standing between
    # a shared secret and a brute force: the passphrase is chosen by an editor
    # for convenience, so it is short and guessable far more often than a
    # password is, and there is no account to lock out instead.
    unlock: {10, :timer.minutes(1)},
    # The media upload API (`/api/media/*`), charged on top of `:api`. Every
    # request is a byte-sniff, a metadata strip (an ffmpeg remux, for A/V),
    # a store and a queued derivation — or a server-side download, for an
    # import — so this bounds the work one address can queue, not just the
    # request count. One a second sustained is a brisk migration script; an
    # editor dragging files into the library goes through the LiveView, not
    # here.
    media_upload: {60, :timer.minutes(1)},
    # Public form submissions — tight per IP; a human fills a handful of
    # forms a minute, a spammer fills hundreds.
    form: {20, :timer.minutes(1)},
    # BYTES of files sent with form submissions (#2263,
    # `KilnCMS.Forms.UploadBudget`), not requests: per client address, and per
    # form whoever sends them. Each byte is read by the malware scanner and
    # the metadata tools and then stored, and `:form` alone admits 160 MB a
    # minute from one address. Charged with the files' real sizes before
    # anything reads them. The form's is five times what one address can
    # send in its window, so no single address can use it up for the others.
    form_upload_bytes: {40_000_000, :timer.minutes(1)},
    form_upload_form_bytes: {2_000_000_000, :timer.minutes(10)},
    # Always-on Swagger UI explorer (#225) — generous for human browsing, caps
    # crawler/abuse traffic against the docs UI.
    docs: {60, :timer.minutes(1)},
    # Infra/SEO endpoints (`/up`, `/sitemap.xml`, `/news-sitemap.xml`, `/robots.txt`). Generous so
    # legitimate load-balancer probes and crawlers are never throttled, while
    # still bounding a flood that would otherwise run an unthrottled DB query
    # (`/up`) or table scan (sitemap cache-miss) per hit.
    probe: {600, :timer.minutes(1)},
    # Inbound payment-provider webhooks. The provider delivers from a small egress
    # IP set and can burst (a dunning run, a redelivery backfill), so the tight
    # `:form` bucket would silently drop real events — and a dropped entitlement
    # event is a paying member locked out. Generous per IP; the real authorization
    # is the HMAC signature, not the rate limit.
    billing_webhook: {300, :timer.minutes(1)},
    # Plugin plug routes (#2272): a webhook receiver, a JSON endpoint, a feed
    # variant. A flood ceiling per client address, sized like `:billing_webhook`
    # (a sender's small egress IP set can burst) and apart from `:api` so a
    # plugin endpoint cannot spend the budget the core APIs share. Whatever
    # authorizes the call is the plugin's (an HMAC, a token), not this.
    plugin_endpoint: {300, :timer.minutes(1)},
    # `/live` root joins per client address (#1183, `KilnCMSWeb.LiveJoinBudget`).
    # A flood ceiling, not a usage cap: a root join happens once per page LOAD
    # (patch/navigate inside a live_session does not remount), so twenty editors
    # behind one office NAT reloading a few times a minute stay far under it,
    # while a scripted replay of one scraped `data-phx-session` token is over
    # it in seconds. Sized like `:delivery` — the same "one address, one
    # minute" shape — rather than like `:auth`, because a mount is not a guess.
    live_join: {300, :timer.minutes(1)},
    # Frames from one ACCOUNT over `/ws/collab` (#1305,
    # `KilnCMSWeb.SocketEventBudget`) — every `handle_in/3` and the `join/3`
    # that opened the channel, keyed on the actor rather than the address
    # (legitimate collaboration is itself a high-frequency stream and one
    # office NAT holds many editors) or the connection (a reconnect must not
    # mint a fresh budget, and the honest recovery from a refusal IS a
    # reconnect). Sized against the fastest human, given what the client emits:
    # one Yjs update per keystroke (~15/s at the very fastest), and awareness
    # frames COALESCED client-side to at most ten a second (`assets/js/collab.js`
    # — without that, a mouse-drag selection re-announced the caret at the
    # browser's event rate and one long drag could reach this on its own). A
    # furious minute is therefore ~900 + 600 + the 15s heartbeat, well under
    # 2,000; a script is over 6,000 in seconds. It is a flood ceiling per
    # account: what it bounds is the per-frame work — a `DocServer` apply and a
    # room fan-out per update, and a full re-authorization (three DB reads)
    # every `SocketReauth.update_floor/0` of them — that one credential could
    # otherwise cause without limit. Over it, the connection is closed and the
    # account's rejoins are refused until the window turns; the client
    # reconciles what it typed meanwhile on the join that succeeds.
    collab_event: {6_000, :timer.minutes(1)},
    # `/ws/gql`, `/ws/bridge`, `/ws/collab` connects per client address
    # (`KilnCMSWeb.SocketJoinBudget`) — the `/ws/*` half of the same
    # threat-model item `:live_join` closed the `/live` half of. Same "one
    # address, one minute" flood-ceiling shape and size; three separate
    # buckets rather than one shared with each other (or with `:live_join`/
    # `:gql`) so a flood against the one of the three that is anonymous by
    # default (`/ws/gql`) cannot spend a budget a signed-in editor's
    # `/ws/collab` session then pays for from the same office NAT.
    gql_join: {300, :timer.minutes(1)},
    bridge_join: {300, :timer.minutes(1)},
    collab_join: {300, :timer.minutes(1)},
    # `GET /api/feed` connects per client address (#2275, `KilnCMSWeb.FeedStream`),
    # charged first, ahead of `:api`. A stream is long-lived and an
    # `EventSource` reconnects on its own after a drop (every few seconds by
    # the `retry:` the stream sends), so a client needs a handful a minute; a
    # reconnect loop that never holds its stream is over it quickly. A refusal
    # is the stream's `200` + `event: busy` (`KilnCMSWeb.FeedStream.JoinBudget`),
    # not a 429, which a native `EventSource` would never retry.
    feed_join: {60, :timer.minutes(1)},
    # Content-list downloads (#2293, `KilnCMSWeb.ContentExportController`), per
    # ACCOUNT (`"actor:" <> id`, like `:collab_event`): an export reads up to
    # 10,000 rows, so the cost bound is how many one editor may start, and an
    # office NAT must not share it. Ten a minute is far above anyone
    # downloading by hand and far below a script looping on the endpoint.
    # Counted in this node's ETS, so a cluster admits that many per node.
    export: {10, :timer.minutes(1)}
  }

  @doc false
  # Test seam: the shipped limits, before the test env's overrides. Nothing in
  # production should read this — `limits/0` is the effective policy. It exists
  # so the suite can still pin the numbers the threat model states for the
  # buckets it also has to raise in order to run (#715).
  @spec default_limits() :: %{atom() => {pos_integer(), pos_integer()}}
  def default_limits, do: @default_limits

  @doc """
  Effective per-bucket limits: the defaults, with any per-bucket overrides from
  `config :kiln_cms, KilnCMSWeb.RateLimit, limits: %{bucket => {limit, scale}}`
  merged over them. Production leaves this unset (the defaults apply); the test
  env raises the buckets the broad controller suites hammer (`:api` etc.) so a
  fast full-suite run doesn't saturate one per-IP window and 429 unrelated tests.
  """
  def limits do
    case configured_limits() do
      # No override (production default): return the constant, no per-request
      # merge/allocation on this hot-path plug.
      empty when map_size(empty) == 0 -> @default_limits
      overrides -> Map.merge(@default_limits, overrides)
    end
  end

  defp configured_limits do
    Application.get_env(:kiln_cms, __MODULE__, []) |> Keyword.get(:limits, %{})
  end

  # A client whose address the transport did not report. Not an address, so it
  # cannot collide with one — every such caller shares one budget, which is the
  # safe reading of "we do not know who this is".
  @unknown_client "unknown"

  @doc """
  The bucket key for a client address.

  One function so that every caller spells an address the same way: the plug
  keys on `conn.remote_ip`, and `KilnCMSWeb.SignInLive` keys on an address
  resolved from a socket handshake (#715). Those two must produce the same
  string for the same client, or the shared `:auth` bucket is two buckets.

  An IPv4 address is itself; an IPv6 address is its `/64` (`"2001:db8:1:2::/64"`),
  and an IPv4-mapped one is the IPv4 address.
  """
  @spec client_key(:inet.ip_address() | nil) :: String.t()
  def client_key(nil), do: @unknown_client

  # An IPv4-mapped IPv6 address is the IPv4 client it wraps: one bucket for
  # both spellings.
  def client_key({0, 0, 0, 0, 0, 0xFFFF, high, low}) when high in 0..0xFFFF and low in 0..0xFFFF,
    do: client_key({high >>> 8, high &&& 0xFF, low >>> 8, low &&& 0xFF})

  # Any other IPv6 client is its /64. A host is handed a whole /64 and can
  # source a request from any address in it, so a bucket per address was no
  # bucket at all: the `:unlock`, `:auth` and `:register` limits never filled.
  def client_key({a, b, c, d, _e, _f, _g, _h} = address) do
    case :inet.ntoa({a, b, c, d, 0, 0, 0, 0}) do
      formatted when is_list(formatted) -> to_string(formatted) <> "/64"
      _invalid -> format(address)
    end
  end

  def client_key(address), do: format(address)

  defp format(address) do
    # `:inet.ntoa/1` answers `{:error, :einval}` rather than raising on anything
    # that is not an address tuple. This runs on a public page's hot path, so
    # the miss shares the unknown bucket instead of 500ing the request.
    case :inet.ntoa(address) do
      formatted when is_list(formatted) -> to_string(formatted)
      _invalid -> @unknown_client
    end
  end

  @doc """
  Returns `:allow` or `{:deny, retry_after_ms}` for the given bucket key.

  The key is a client address from `client_key/1` for every address-keyed
  bucket, and an account (or connection) key from
  `KilnCMSWeb.SocketEventBudget.key/1` for the socket event buckets (#1305).
  Whichever it is, one function spells it, so two charges for the same client
  land on the same key.

  `cost` is how many of the bucket's requests this one counts as. It is 1 except
  for a batched body, which pays for each operation or message it carries
  (`KilnCMSWeb.Plugs.GraphqlBatchLimit`, `KilnCMSWeb.Plugs.McpBatchLimit`).
  """
  def check(bucket, key, cost \\ 1)
      when is_atom(bucket) and is_binary(key) and is_integer(cost) and cost > 0 do
    {limit, scale} = Map.fetch!(limits(), bucket)

    case charge(bucket, key, scale, limit, cost) do
      {:allow, _count} -> :allow
      {:deny, retry_after} -> {:deny, retry_after}
    end
  end

  @doc """
  Charges `key` once on `bucket`'s counter, refused above `limit` instead of the
  bucket's own: `{:allow, count}` with the count after this charge, or
  `{:deny, retry_after_ms}`.

  For the per-class ceilings inside `:delivery` (#2243): every class charges the
  one `"delivery:<ip>"` counter, each against its own ceiling, and the plug
  compares the returned count with a site's lower ceiling. The bucket's window
  is used as-is (never a per-class window; Hammer keys a window by its index,
  not its length). Not for the credential buckets, whose limit is the
  guessing bound and is never a caller's to choose.
  """
  @spec check_limit(atom(), String.t(), pos_integer()) ::
          {:allow, pos_integer()} | {:deny, non_neg_integer()}
  def check_limit(bucket, key, limit)
      when is_atom(bucket) and bucket not in @shared_buckets and is_binary(key) and
             is_integer(limit) and limit > 0 do
    {_limit, scale} = Map.fetch!(limits(), bucket)
    hit(bucket_key(bucket, key), scale, limit, 1)
  end

  @doc """
  The index of the fixed `scale` window a `hit/3` or `hit/4` made now is
  counted in (`Hammer.ETS.FixWindow` keys a row `{key, index}`). Read it
  before charging to hand `refund/3` the window the charge landed in.
  """
  @spec window_index(pos_integer()) :: non_neg_integer()
  def window_index(scale) when is_integer(scale) and scale > 0,
    do: div(System.system_time(:millisecond), scale)

  @doc """
  Gives back one charge a `hit/3` or `hit/4` made on `key` in window `index`
  (`window_index/1`), never taking the count below zero, and returns the new
  count. For a caller that charged before it knew whether the work could run
  (`KilnCMS.CrawlerVerification`, #2588).

  Only while window `index` is still the current one: once it has closed,
  the charge expired with it, so the refund touches nothing and answers `0`
  rather than lowering the next window's count.

  Hammer's own `inc/3` takes a positive increment only; this is the same
  counter update on the same row, with a floor. Raises `ArgumentError` if the
  row is not in the shape Hammer stores.
  """
  @spec refund(String.t(), pos_integer(), non_neg_integer()) :: non_neg_integer()
  def refund(key, scale, index)
      when is_binary(key) and is_integer(scale) and scale > 0 and is_integer(index) and
             index >= 0 do
    if window_index(scale) == index do
      full_key = {key, index}

      :ets.update_counter(
        __MODULE__,
        full_key,
        {2, -1, 0, 0},
        {full_key, 0, (index + 1) * scale}
      )
    else
      0
    end
  end

  @doc """
  Milliseconds until `bucket`'s current fixed window closes: the retry-after of
  a refusal decided after the charge (a site's ceiling under `check_limit/3`'s).
  Hammer's windows are clock-aligned, so this is the same for every key.
  """
  @spec window_remaining_ms(atom()) :: pos_integer()
  def window_remaining_ms(bucket) when is_atom(bucket) do
    {_limit, scale} = Map.fetch!(limits(), bucket)
    scale - rem(System.system_time(:millisecond), scale)
  end

  @doc """
  Whether `bucket` is counted cluster-wide (`KilnCMS.Accounts.ThrottleStore`)
  rather than per node.
  """
  @spec shared?(atom()) :: boolean()
  def shared?(bucket), do: bucket in @shared_buckets

  @doc """
  The `KilnCMS.Accounts.ThrottleStore` bucket a shared `bucket` is stored under.
  """
  @spec store_bucket(atom()) :: String.t()
  def store_bucket(bucket) when bucket in @shared_buckets, do: "ip:#{bucket}"

  defp charge(bucket, key, scale, limit, cost) when bucket in @shared_buckets,
    do: ThrottleStore.hit(store_bucket(bucket), key, scale, limit, cost)

  defp charge(bucket, key, scale, limit, cost),
    do: hit(bucket_key(bucket, key), scale, limit, cost)

  defp bucket_key(bucket, key), do: "#{bucket}:#{key}"
end
