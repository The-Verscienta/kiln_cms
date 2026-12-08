# 0104. A search the budget cuts gets a grace window, then a kill, not a server-side `statement_timeout`

- **Status** — accepted (2026-12-08), recording the choice that shipped with
  #2614 in 1.12.0.
- **References** — [#2614](https://github.com/The-Verscienta/kiln_cms/issues/2614)
  and [#3162](https://github.com/The-Verscienta/kiln_cms/pull/3162), the grace
  window; [#3163](https://github.com/The-Verscienta/kiln_cms/issues/3163),
  which asked for this record; #2166, which introduced the budget; #1712, the
  pool starvation that rules out holding a checkout. `run/3` in `lib/kiln_cms/search/budget.ex`,
  `KilnCMS.Search.cut_grace/0`, `KilnCMS.Search.query_budget/0`. The guides
  are [Search and the pool](../performance.md#search-and-the-pool) and
  [Search budget cuts](../observability.md#search-budget-cuts).
- **Changelog** — [1.12.0, Changed](../changelog/v1.12.0.md#search-budget-cut-grace).

## The problem

Since #2166 a search has a time budget, `query_budget` (1,500 ms by default).
At `section_concurrency` above 1 (the default is 2) its content sections run
as tasks, and the budget is enforced: a section still running at the
deadline is stopped. Before #3162 it was stopped at the deadline with
`Task.shutdown(task, :brutal_kill)`.

#2614 asked what that kill costs, and whether each query should be bounded
on the server instead. #3162 measured it against a raw Postgrex pool of 2 on
local Postgres, with a `pg_stat_activity` watcher:

| Case | Result |
|---|---|
| `brutal_kill` mid-query (`pg_sleep(5)`, 4 runs) | Each kill disconnected one connection. It reconnected 3–4.5 ms later (localhost, no TLS). |
| Does the backend keep running? (`pg_sleep`, and a CPU-bound `count(*)` over `generate_series(1,2e8)`) | No. The old backend was gone within 100 ms: Postgrex sends a `CancelRequest` before closing the socket. |
| `BEGIN; SET LOCAL statement_timeout=200; …` | Error `57014` after 280 ms, with no disconnect, and the setting did not leak to later checkouts. |
| Cost per query | `SELECT 1`: 140 µs. With a transaction and `SET LOCAL`: 491 µs, about +350 µs and 3 extra round trips. |

So a kill leaves no query running on the server. What it costs is the
connection: DBConnection drops it and opens a new one, a TLS handshake and
authentication against a remote database, at most `section_concurrency`
times per cut sweep. In the SQL sandbox the connection dropped is the test's
own.

## Decision

- **Grace, then kill.** `run/3` in `lib/kiln_cms/search/budget.ex` takes a `:grace`
  option (0 by default, so the module stays generic). Once the deadline
  passes it starts nothing new and gives the sections still running `grace`
  more milliseconds to return on their own. A section that returns in time
  is `{:done, result}`, with every leg it finished. Only the tasks still
  running after the grace are brutal-killed and cut, keeping what they had
  already emitted.
- **Search passes `grace: cut_grace()`.** `cut_grace` is set under
  `config :kiln_cms, KilnCMS.Search` and defaults to 100 ms. A section
  checks the deadline between its legs, so most return within one query of
  it. `cut_grace: 0` kills at the deadline, as before.
- **The kill stays the backstop.** Postgrex cancels a killed task's query
  on the server, so a query that outruns the grace does not keep running
  there.
- **It is measured.** A sweep whose deadline passes with sections still
  running emits `[:kiln_cms, :search, :budget, :cut]` with `returned` and
  `killed`, exported as the Prometheus sums
  `kiln_cms_search_budget_cut_returned` and
  `kiln_cms_search_budget_cut_killed`. A killed section that was mid-query is
  one reconnect, so `killed` bounds the reconnects.

The tail cost is accepted: a search the budget cuts may answer up to
`cut_grace` after `query_budget`. The total was never strictly bounded
anyway, because the second round reads the hydrated hits whatever the clock
says.

## Rejected

- **A per-leg `SET LOCAL statement_timeout`.** It bounds each query on the
  server with no disconnect, but `SET LOCAL` needs a transaction: about 3
  extra round trips and +350 µs on every query of every search (around 40
  per sweep), paid to avoid a reconnect of roughly 5 ms on the rare sweep the
  budget cuts. It would also put every search read inside a transaction.
- **A session `SET`/`RESET` under `Repo.checkout`.** It holds one checkout
  across Elixir work between the queries. Holding a checkout for a whole
  search is what starved the pool in #1712.
- **Answering at the deadline and reaping the stragglers later.** The
  tasks, and the connections they hold, would outlive the request that
  started them, so the pool would carry work nobody waits for.
- **Deadline checks inside each leg.** Dropped in review: they would have
  missed the vector, tag and fuzzy legs, which is where the time goes.

## Consequences

- At `section_concurrency` 1 nothing changes: the sections run in the
  caller's process, the deadline is only checked between legs, and there is
  nothing to kill.
- The grace does not remove every reconnect. A query longer than the grace
  is still killed, and a section that was waiting for a connection at the
  deadline may get one during the grace and start its query.
- 100 ms is a judgment, not a measurement. The two metrics are how to tune
  it.
- The test config sets `cut_grace` to 1,000 ms, so a kill does not take down
  a test's sandbox connection.

## When to revisit

- When `kiln_cms_search_budget_cut_killed` stays high in production
  relative to `kiln_cms_search_budget_cut_returned`: the queries in flight
  at the deadline run longer than the grace, and either the grace or the
  slow leg needs attention. The per-leg times in `Server-Timing` on a
  partial `GET /api/search` answer show which leg.
- Behind a connection pooler that drops a `CancelRequest` (or routes it to a
  different server connection than the query's). The decision rests on
  Postgrex's cancel stopping the query on the server; without it, a killed
  task's query keeps running until it ends, and a server-side
  `statement_timeout` becomes the only bound.
