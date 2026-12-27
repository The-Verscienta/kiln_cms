defmodule KilnCMS.ReadbackReportingTest do
  @moduledoc """
  What is reported of read-back checks (#3951): how one ended, how long the page
  took, a site's numbers, the telemetry event and `mix kiln.propagation`.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS
  alias KilnCMS.Readback
  alias Mix.Tasks.Kiln.Propagation, as: Task

  @at ~U[2026-12-19 12:00:00.000000Z]

  defp seed!(attrs) do
    Ash.Seed.seed!(
      CMS.ReadbackCheck,
      Map.merge(
        %{
          org_id: KilnCMS.Accounts.default_org_id(),
          document_type: "page",
          document_id: Ecto.UUID.generate(),
          event: "page.unpublished",
          kind: :withdraw,
          url: "https://www.example.com/blog/x",
          url_template: template(),
          expected_revision: @at,
          transitioned_at: @at,
          acknowledged_at: @at
        },
        attrs
      )
    )
  end

  defp verified!(ms, attrs \\ %{}) do
    at = DateTime.add(@at, ms, :millisecond)
    seed!(Map.merge(%{state: :verified, verified_at: at, settled_at: at}, attrs))
  end

  defp ended!(state, attrs \\ %{}), do: seed!(Map.merge(%{state: state, settled_at: @at}, attrs))

  defp summary(opts \\ []) do
    Readback.summary(
      KilnCMS.Accounts.default_org_id(),
      Keyword.merge([since: DateTime.add(@at, -1, :hour)], opts)
    )
  end

  describe "outcome/1" do
    test "a check is in progress until it is settled, whatever its state" do
      for state <- CMS.ReadbackCheck.states() do
        assert Readback.outcome(%{state: state, settled_at: nil}) == :in_progress
      end
    end

    test "one settled before any look was finished ended without an answer" do
      outcomes =
        for state <- CMS.ReadbackCheck.states(),
            do: {state, Readback.outcome(%{state: state, settled_at: @at})}

      assert {[waiting: :no_answer, acknowledged: :no_answer], others} =
               Enum.split_with(outcomes, &(elem(&1, 1) == :no_answer))

      assert Enum.all?(others, fn {state, outcome} -> state == outcome end)
    end
  end

  describe "elapsed/1" do
    test "is the range between the last wrong look and the right one" do
      stale_at = DateTime.add(@at, 20, :second)
      check = verified!(50_000, %{last_stale_at: stale_at})
      assert Readback.elapsed(check) == %{from_ms: 20_000, to_ms: 50_000}
      assert Readback.elapsed(verified!(5_000)) == %{from_ms: 0, to_ms: 5_000}
    end

    test "is nothing for a page that was never right" do
      assert Readback.elapsed(ended!(:stale, %{last_stale_at: @at})) == nil
    end
  end

  describe "summary/2" do
    test "keeps the unresolved checks apart from the times" do
      for ms <- [1_000, 2_000, 9_000], do: verified!(ms)
      times = Map.take(summary(), [:verified, :p50_ms, :p95_ms, :max_ms])
      assert times == %{verified: 3, p50_ms: 2_000, p95_ms: 9_000, max_ms: 9_000}

      ended!(:stale)
      ended!(:stale)
      ended!(:unreachable)
      ended!(:unsupported)
      ended!(:not_delivered)
      ended!(:waiting)
      ended!(:acknowledged)
      ended!(:superseded)
      seed!(%{state: :stale})
      seed!(%{state: :waiting})

      summary = summary()
      assert Map.take(summary, Map.keys(times)) == times
      assert %{in_progress: 2, superseded: 1, unresolved: 7} = summary

      assert summary.unresolved_by == %{
               stale: 2,
               unreachable: 1,
               unsupported: 1,
               not_delivered: 1,
               no_answer: 2
             }
    end

    test "is of one kind, one window and one site" do
      verified!(1_000)
      verified!(2_000, %{kind: :publish})
      verified!(3_000, %{kind: :update})
      verified!(4_000, %{transitioned_at: DateTime.add(@at, -2, :hour)})
      verified!(5_000, %{org_id: org("summary").id})

      assert %{verified: 1, max_ms: 1_000} = summary()
      assert %{verified: 1, max_ms: 2_000} = summary(kind: :publish)
      assert %{verified: 1, max_ms: 3_000} = summary(kind: :update)
    end

    test "with nothing checked has no times" do
      assert %{verified: 0, p50_ms: nil, p95_ms: nil, max_ms: nil, unresolved_by: by} = summary()
      assert by == %{}
    end
  end

  describe "for_document/3" do
    test "is the document's own checks on its own site, newest first" do
      id = Ecto.UUID.generate()
      first = ended!(:stale, %{document_id: id})
      second = verified!(1, %{document_id: id, transitioned_at: DateTime.add(@at, 1, :hour)})
      ended!(:stale)
      ended!(:stale, %{document_id: id, document_type: "post"})
      other = org("document")
      ended!(:stale, %{document_id: id, org_id: other.id})

      ids = fn org -> "page" |> Readback.for_document(id, org) |> elem(0) |> Enum.map(& &1.id) end
      assert ids.(first.org_id) == [second.id, first.id]
      assert [theirs] = ids.(other.id)
      assert theirs not in [first.id, second.id]
    end
  end

  describe "the telemetry event" do
    setup do
      test = self()
      id = "readback-settled-#{System.unique_integer([:positive])}"

      :telemetry.attach(id, Readback.telemetry_event(), &__MODULE__.forward/4, test)
      on_exit(fn -> :telemetry.detach(id) end)

      stub_hook()
      admin = user(:admin)
      endpoint = endpoint!(admin)
      %{admin: admin, endpoint: endpoint, target: target!(endpoint, admin)}
    end

    test "comes once for a verified check, with the time it took", ctx do
      page = verified_page!(ctx.admin)
      assert_received {:settled, %{count: 1, elapsed_ms: ms}, metadata}
      assert is_integer(ms) and ms >= 0
      assert metadata == %{kind: :publish, state: :verified, org_id: page.org_id}

      look(last_check(page))
      refute_received {:settled, _, _}
    end

    test "has no time for a check that ended any other way", ctx do
      page = page!(ctx.admin)
      edited = CMS.update_page!(page, %{title: "Edited"}, actor: ctx.admin)
      assert_received {:settled, measurements, %{kind: :publish, state: :superseded}}
      assert measurements == %{count: 1}

      stub_hook(500)
      deliver()
      assert %{state: :not_delivered} = last_check(edited)
      assert_received {:settled, %{count: 1}, %{kind: :update, state: :not_delivered}}
    end

    test "says a check expired without an answer, not that it is acknowledged", ctx do
      page = page!(ctx.admin)
      deliver()
      refute_received {:settled, _, _}

      :ok = page |> last_check() |> Readback.expire()
      assert_received {:settled, %{count: 1}, %{state: :no_answer}}
    end

    @doc false
    # Handlers run in the process that settled the check.
    def forward(_event, measurements, metadata, test),
      do: if(self() == test, do: send(test, {:settled, measurements, metadata}))
  end

  describe "mix kiln.propagation" do
    test "prints the checks apart from the webhooks, and by how they ended" do
      line =
        Task.readback_line(%{
          kind: :withdraw,
          verified: 40,
          p50_ms: 9_100,
          p95_ms: 64_000,
          max_ms: 301_200,
          in_progress: 1,
          unresolved: 3,
          unresolved_by: %{unreachable: 2, no_answer: 1},
          superseded: 4
        })

      assert line ==
               "withdraw  read-back  verified=40  p50=9.10s  p95=64.00s  max=301.20s  " <>
                 "in-progress=1  unresolved=3 (no-answer=1 unreachable=2)  superseded=4"
    end

    test "with none unresolved and none verified" do
      empty = %{
        verified: 0,
        p50_ms: nil,
        p95_ms: nil,
        max_ms: nil,
        in_progress: 1,
        unresolved: 0,
        unresolved_by: %{},
        superseded: 0
      }

      assert Task.readback_line(Map.put(empty, :kind, :update)) ==
               "update    read-back  verified=0  p50=-  p95=-  max=-  " <>
                 "in-progress=1  unresolved=0  superseded=0"
    end
  end
end
