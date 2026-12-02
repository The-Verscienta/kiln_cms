defmodule KilnCMSWeb.ConnCase do
  @moduledoc """
  This module defines the test case to be used by
  tests that require setting up a connection.

  Such tests rely on `Phoenix.ConnTest` and also
  import other functionality to make it easier
  to build common data structures and query the data layer.

  Finally, if the test case interacts with the database,
  we enable the SQL sandbox, so changes done to the database
  are reverted at the end of every test. If you are using
  PostgreSQL, you can even run database tests asynchronously
  by setting `use KilnCMSWeb.ConnCase, async: true`, although
  this option is not recommended for other databases.
  """

  use ExUnit.CaseTemplate

  using do
    quote do
      # The default endpoint for testing
      @endpoint KilnCMSWeb.Endpoint

      use KilnCMSWeb, :verified_routes

      # Import conveniences for testing with connections. `build_conn/0` is
      # deliberately NOT Phoenix's: this module shadows it so a second conn
      # built mid-test peers from its own address too (#1356) — see
      # `build_conn/0` below. The path/method arities stay Phoenix's.
      import Plug.Conn
      import Phoenix.ConnTest, except: [build_conn: 0]
      import KilnCMSWeb.ConnCase
      # `today/0` (one clock read per test) and `stable_day/1` (re-run once
      # if UTC midnight passed under the body) — the #1358 clock-edge tools.
      import KilnCMS.Test.StableDay
    end
  end

  setup tags do
    # See `KilnCMS.DataCase`'s setup — a leaked RateLimit env (#1614) fails
    # here by name instead of as a 429 from the shipped limits.
    KilnCMS.RateLimitHelpers.assert_test_limits!()
    KilnCMS.DataCase.setup_sandbox(tags)
    # `@tag :console_host_declared` (ADR 0093): run as if KILN_CONSOLE_HOST
    # were set, for this test process only.
    KilnCMS.ConsoleOriginHelpers.maybe_declare(tags)
    # Every ConnCase test gets its own peer + `remote_ip` by default (#936).
    # Without this, a loopback address makes every file charge the same
    # rate-limit buckets, and any test that *reads* a counter is coupled to
    # the rest of the suite. Opt back into the shared bucket with
    # `loopback_conn/0`.
    {:ok, conn: build_conn()}
  end

  @doc """
  `Phoenix.ConnTest.build_conn/0`, peering from an address no other request
  in the run will reuse.

  Shadowed at the case level (#1356) because the bare Phoenix version was the
  suite's steadiest flake seed: the setup conn got a unique address (#936),
  but every SECOND conn built mid-test — a signed federation delivery, a
  fresh-session GET — silently peered from 127.0.0.1, the one bucket every
  other bare conn in every other file charges. Four CI 429s in two weeks
  came from exactly that shape. A test that *means* the shared address says
  so with `loopback_conn/0`.
  """
  @spec build_conn() :: Plug.Conn.t()
  def build_conn do
    {conn, _ip} = KilnCMS.RateLimitHelpers.client_conn(Phoenix.ConnTest.build_conn())
    conn
  end

  @doc """
  Point `conn` at an organization's own host, so the request resolves to that
  tenant (epic #336).

  Here rather than re-derived per test file: this one line encodes the
  subdomain-tenancy contract — an org's `slug` under `KilnCMSWeb.Tenant.base_host/0`
  — and every copy of it has to be found by grep the next time that spelling
  changes.
  """
  @spec org_conn(Plug.Conn.t(), KilnCMS.Accounts.Organization.t()) :: Plug.Conn.t()
  def org_conn(conn, org), do: %{conn | host: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"}

  @doc """
  Point `conn` at the main host: the endpoint's own (`PHX_HOST`, the passkeys'
  RP ID). A conn's default `www.example.com` is a host like any tenant site's,
  where second factors are not managed (`KilnCMSWeb.SecondFactorGate.setup_host?/1`);
  a test that drives `/editor/settings`' factor sections runs here.
  """
  @spec main_host_conn(Plug.Conn.t()) :: Plug.Conn.t()
  def main_host_conn(conn), do: %{conn | host: URI.parse(KilnCMSWeb.Endpoint.url()).host}

  @doc """
  Narrow a rendered console page to its own body, `<main id="main">`.

  The console shell carries a notification bell whose dropdown renders content
  titles and `?comment=` deep links of its own (#1320), so a whole-page
  `refute html =~ …` can no longer tell a page's list apart from the chrome
  around it. Scoped to `#main`, the assertion means what it says again.
  """
  @spec main_html(String.t()) :: String.t()
  def main_html(html) do
    html |> Floki.parse_document!() |> Floki.find("#main") |> Floki.raw_html()
  end

  @doc """
  Assert `conn` answered `status` with HTML whose inline scripts a browser
  runs under the response's own policy (#2715): `script-src` names a nonce,
  and every executable inline `<script>` in `<head>` (no `src`, no data
  `type` such as JSON-LD) carries exactly that nonce. The root layout's theme
  script is one of them, so this is the check that a page honors the
  visitor's light/dark theme. Returns the HTML.
  """
  @spec assert_inline_scripts_run(Plug.Conn.t(), pos_integer()) :: String.t()
  def assert_inline_scripts_run(conn, status) do
    html = Phoenix.ConnTest.html_response(conn, status)

    [policy] = Plug.Conn.get_resp_header(conn, "content-security-policy")

    [_, nonce] =
      Regex.run(~r/script-src [^;]*'nonce-([^']+)'/, policy) ||
        ExUnit.Assertions.flunk("no nonce in script-src: #{policy}")

    inline =
      html
      |> LazyHTML.from_document()
      |> LazyHTML.query("head script:not([src]):not([type])")

    count = Enum.count(inline)

    ExUnit.Assertions.assert(count >= 1, "no inline script in <head>")

    ExUnit.Assertions.assert(
      LazyHTML.attribute(inline, "nonce") == List.duplicate(nonce, count),
      "an inline <head> script does not carry the policy's nonce #{nonce}"
    )

    html
  end

  @doc """
  A bare `Phoenix.ConnTest.build_conn/0` peering from loopback — the shared
  rate-limit bucket. Opt in only when a test *needs* every request to share one
  address (e.g. proving a per-account budget is not per-IP).
  """
  @spec loopback_conn() :: Plug.Conn.t()
  def loopback_conn, do: Phoenix.ConnTest.build_conn()

  @doc """
  Give `conn` a client address no other request in the run will reuse, so a
  per-IP rate limiter cannot couple two unrelated tests.

  Delegates to `KilnCMS.RateLimitHelpers.client_conn/1` (#936): one scheme for
  every file, including the ones that used to draw from 250 loopback addresses
  with `rem(unique_integer, 250)` and collide under load.
  """
  @spec unique_ip(Plug.Conn.t()) :: Plug.Conn.t()
  def unique_ip(conn) do
    {conn, _ip} = KilnCMS.RateLimitHelpers.client_conn(conn)
    conn
  end

  @doc """
  Render `view` until `substring` is present (or absent, with `present?: false`),
  or fail after `timeout_ms`.

  For anything that arrives over PubSub — a Presence join/leave, a broadcast
  patch — where the write and the render are in different processes and nothing
  in the test can synchronise them.

  Three files carried a copy of this budgeted `tries \\\\ 40` at `sleep(25)`:
  **one second**, which is fine on a developer's machine and not fine on a
  loaded CI runner. It failed `main` on 2026-08-09 (`PreviewLiveTest`, "leaving
  drops a viewer") on a presence-leave diff that took longer than a second.

  Expressed as a deadline rather than an iteration count, so shortening the poll
  interval later cannot silently shrink the budget — which is how a `tries`
  count decays into a flake. A generous timeout costs nothing when the condition
  is met: the loop returns on the first successful render.

  The deadline loop itself lives in `KilnCMS.Test.Eventually` (#1349) — reach
  for it directly when the condition is not a substring of a LiveView render.
  """
  @spec eventually(term(), String.t(), boolean(), pos_integer()) :: String.t()
  def eventually(view, substring, present? \\ true, timeout_ms \\ 5_000) do
    KilnCMS.Test.Eventually.eventually(
      fn ->
        html = Phoenix.LiveViewTest.render(view)
        String.contains?(html, substring) == present? && html
      end,
      timeout_ms: timeout_ms,
      message: fn ->
        "expected #{inspect(substring)} #{if present?, do: "in", else: "gone from"} " <>
          "the render within #{timeout_ms}ms"
      end
    )
  end
end
