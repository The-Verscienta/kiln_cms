defmodule Mix.Tasks.Kiln.Propagation do
  @shortdoc "Publish and withdrawal propagation p50/p95 (#1927), read-back results (#3951)"

  @moduledoc """
  How long publishes and withdrawals took to reach every webhook endpoint,
  from the propagation records (`KilnCMS.Propagation`):

      mix kiln.propagation                    # the last 7 days, both kinds
      mix kiln.propagation --days 1
      mix kiln.propagation --kind withdraw    # unpublish-to-last-endpoint only
      mix kiln.propagation --kind update      # read-back checks of live edits only
      mix kiln.propagation --org-id UUID      # a site other than the default

  One line per kind:

      withdraw  n=42  p50=0.38s  p95=1.92s  max=4.10s  lost=0  no-endpoints=3  open=1

  `n` and the percentiles cover transitions whose every endpoint answered 2xx,
  measured from the transition to the last endpoint's 2xx. `lost` counts
  transitions where an endpoint was given up on (for a withdrawal, one that is
  on the governance trail as "Retraction not delivered"), `no-endpoints` the
  ones sent to none, and `open` the ones still waiting on a delivery or the
  CDN purge. `docs/benchmarks.md` describes how the published number was
  taken.

  ## Read-back checks

  A site that approved page addresses (`KilnCMS.Readback`, #3951) gets another
  line for each kind that had a check in the window, live edits (`update`)
  included:

      withdraw  read-back  verified=40  p50=9.10s  p95=64.00s  max=301.20s  in-progress=1  unresolved=3 (stale=1 unreachable=2)  superseded=4

  It counts checks: one page address, one change. `verified` and the
  percentiles cover the checks whose page showed the change, from the change to
  the look that saw it, which is the longest it can have taken. `unresolved`
  counts the ones that ended without that, by how they ended (`no-answer`: no
  look was finished), `in-progress` the ones still being looked at, and
  `superseded` the ones a newer change replaced. Each look is one anonymous
  request from Kiln's own server, and says nothing of another CDN region or a
  browser's cache.
  """
  use Mix.Task

  @requirements ["app.start"]

  @switches [org_id: :string, days: :integer, kind: :string]

  @impl Mix.Task
  def run(args) do
    {opts, _positional} = OptionParser.parse!(args, strict: @switches)
    org_id = opts[:org_id] || KilnCMS.Accounts.default_org_id()
    days = Keyword.get(opts, :days, 7)

    if days < 1, do: Mix.raise("--days must be at least 1")

    since = DateTime.add(DateTime.utc_now(), -days, :day)

    Mix.shell().info("Propagation for org #{org_id}, last #{days} day(s):")

    kinds = kinds(opts)

    # An edit opens no propagation record, so it has no line here.
    for kind <- kinds, kind != :update do
      org_id
      |> KilnCMS.Propagation.percentiles(kind: kind, since: since)
      |> line()
      |> Mix.shell().info()
    end

    for kind <- kinds do
      stats = KilnCMS.Readback.summary(org_id, kind: kind, since: since)
      if checked?(stats), do: stats |> readback_line() |> Mix.shell().info()
    end
  end

  defp kinds(opts) do
    case opts[:kind] do
      nil -> [:withdraw, :publish, :update]
      "withdraw" -> [:withdraw]
      "publish" -> [:publish]
      "update" -> [:update]
      other -> Mix.raise("--kind must be withdraw, publish or update, got #{inspect(other)}")
    end
  end

  defp checked?(stats),
    do: stats.verified + stats.in_progress + stats.unresolved + stats.superseded > 0

  @doc false
  def line(stats) do
    Enum.join(
      [
        String.pad_trailing(to_string(stats.kind), 9),
        "n=#{stats.count}",
        "p50=#{seconds(stats.p50_ms)}",
        "p95=#{seconds(stats.p95_ms)}",
        "max=#{seconds(stats.max_ms)}",
        "lost=#{stats.lost}",
        "no-endpoints=#{stats.no_endpoints}",
        "open=#{stats.open}"
      ],
      "  "
    )
  end

  @doc false
  def readback_line(stats) do
    Enum.join(
      [
        String.pad_trailing(to_string(stats.kind), 8) <> "  read-back",
        "verified=#{stats.verified}",
        "p50=#{seconds(stats.p50_ms)}",
        "p95=#{seconds(stats.p95_ms)}",
        "max=#{seconds(stats.max_ms)}",
        "in-progress=#{stats.in_progress}",
        "unresolved=#{stats.unresolved}" <> by_outcome(stats.unresolved_by),
        "superseded=#{stats.superseded}"
      ],
      "  "
    )
  end

  defp by_outcome(counts) when counts == %{}, do: ""

  defp by_outcome(counts) do
    counts
    |> Enum.map(fn {outcome, count} ->
      "#{outcome |> to_string() |> String.replace("_", "-")}=#{count}"
    end)
    |> Enum.sort()
    |> Enum.join(" ")
    |> then(&" (#{&1})")
  end

  defp seconds(nil), do: "-"
  defp seconds(ms), do: :erlang.float_to_binary(ms / 1000, decimals: 2) <> "s"
end
