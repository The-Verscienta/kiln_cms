defmodule KilnCMSWeb.Plugs.ApiCORS do
  @moduledoc """
  Applies CORS to the headless API surfaces (`/api/*`, `/gql`) only.

  Mounted in the endpoint **before** the router: a CORS preflight is an
  `OPTIONS` request, and Phoenix matches a route (by method) before running its
  pipeline — so an `OPTIONS` to a `get`-only route would 404 before any pipeline
  plug could answer it. Handling CORS here, ahead of routing, lets Corsica reply
  to (and halt) preflight requests, and adds the response headers to actual
  cross-origin reads. Non-API paths pass through untouched so browser pages keep
  their same-origin posture, and so does `/api/updater` (ADR 0121): the
  updater is a program on the host, so no origin is granted anything there.

  Allowed origins are resolved per request by `KilnCMSWeb.CORS` from runtime
  config; see that module and `config/runtime.exs`.
  """
  @behaviour Plug

  # Built once at compile time; the `{mod, fun, args}` origin is still evaluated
  # per request, so runtime `CORS_ORIGINS` changes are honoured.
  # `PATCH`/`DELETE` are needed for the write API (#330) so an external front end
  # (e.g. the visual-editing bridge, #355) can round-trip edits cross-origin —
  # a `PATCH /api/json/<type>/:id` preflight must be answered. Reads stay GET.
  # `retry-after` is exposed because the API documents it as part of a contract:
  # the second-factor exchange (#726) and every rate-limited route answer a 429
  # with it, and `docs/api.md` tells clients to back off by it. A browser hides
  # every response header that is not on this list, so without it
  # `res.headers.get('retry-after')` is `null` for exactly the allow-listed
  # front ends `CORS_ORIGINS` exists to serve — a documented header that the
  # audience it was documented for cannot read. `etag` / `if-match` are the
  # same argument for optimistic concurrency: a browser front end that cannot
  # read the tag cannot send it back, and one that cannot send `If-Match`
  # cross-origin cannot make a guarded write at all.
  # `x-kiln-preview-token` is how `bridge.js` presents a preview token to
  # `GET /api/visual-editing/...`; a custom request header is refused at the
  # preflight unless it is listed here.
  @corsica Corsica.init(
             origins: {KilnCMSWeb.CORS, :allowed_origin?, []},
             allow_methods: ["GET", "POST", "PATCH", "DELETE", "OPTIONS"],
             allow_headers: [
               "authorization",
               "content-type",
               "x-api-key",
               "if-match",
               "x-kiln-preview-token",
               # A browser front end that cannot send `Idempotency-Key`, or read
               # back whether a response was a replay, cannot retry a write
               # safely at all.
               "idempotency-key",
               # `GET /api/feed` (#2275): an `EventSource` sends the last
               # event id back on a reconnect, and a polyfill or `fetch`
               # stream sets it by hand — refused at the preflight otherwise.
               "last-event-id"
             ],
             expose_headers: ["retry-after", "etag", "idempotency-replayed"],
             max_age: 600
           )

  @impl true
  def init(_opts), do: []

  @impl true
  # The updater's routes (ADR 0121) are called by a program on the host,
  # never by a page: no origin is allowed, and a preflight gets no answer.
  def call(%Plug.Conn{path_info: ["api", "updater" | _]} = conn, _opts), do: conn
  def call(%Plug.Conn{path_info: ["api" | _]} = conn, _opts), do: Corsica.call(conn, @corsica)
  def call(%Plug.Conn{path_info: ["gql" | _]} = conn, _opts), do: Corsica.call(conn, @corsica)
  def call(conn, _opts), do: conn
end
