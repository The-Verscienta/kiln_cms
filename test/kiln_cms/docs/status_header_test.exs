defmodule KilnCMS.Docs.StatusHeaderTest do
  @moduledoc """
  Planning documents and spikes state their status in their opening lines.

  These are the documents an evaluator reads to learn what shipped, and they
  drifted in both directions (#1313): `advanced-analytics-plan.md` said
  "design only" above a phase table of "done" rows, `content-experiments-plan.md`
  had no status at all for a feature with a UI, and the collaboration spike
  read as shipped while the flag is off in production.

  A test cannot check that a status is *true*, but it can make a missing one
  impossible — and a `Status:` line in the first lines is what a reviewer sees
  in the diff when the phase table below it changes. See CONTRIBUTING.md,
  "Documentation".
  """
  use ExUnit.Case, async: true

  @docs Path.expand("../../../docs", __DIR__)
  @head_lines 20

  test "roadmaps, plans and spikes have a Status: line near the top" do
    plans = Path.wildcard(Path.join(@docs, "*-{plan,spike}.md"))
    dated = Path.wildcard(Path.join(@docs, "plans/*.md"))

    # A broken glob would otherwise pass vacuously.
    assert length(plans) >= 5
    assert dated != []

    files =
      plans ++
        dated ++
        Enum.map(
          ~w(../ROADMAP.md ../KilnCMS_Project_Plan.md ../kiln-cms-plan-v2.md
             planning-index.md architecture.md adoption-strategy.md sustainability.md
             release-lifecycle.md path-forward.md search-roadmap.md roadmap-1.0.md
             competitive-gaps-todo.md differentiator-opportunities.md
             kiln-v2-implementation-guide.md content-editor-modernization.md),
          &Path.expand(&1, @docs)
        )

    missing =
      for file <- files,
          head = file |> File.stream!() |> Enum.take(@head_lines) |> Enum.join(),
          not String.contains?(head, "Status:") do
        Path.relative_to(file, Path.dirname(@docs))
      end

    assert missing == [],
           "these documents have no `Status:` line in their first #{@head_lines} lines: " <>
             Enum.join(missing, ", ")
  end
end
