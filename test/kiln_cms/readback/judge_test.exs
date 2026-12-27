defmodule KilnCMS.Readback.JudgeTest do
  @moduledoc """
  Every row of the table in `KilnCMS.Readback.Judge`, for a publish, an edit and
  a withdrawal under each condition (#3951).
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Readback.Judge

  @id "3f0c8c1e-7b52-4c6b-9a43-0d0f5d1d2a77"
  @other "11111111-1111-4111-8111-111111111111"
  @before ~U[2026-12-19 10:00:00.000000Z]
  @expected ~U[2026-12-19 12:00:00.123456Z]
  @later ~U[2026-12-19 13:00:00.000000Z]
  @now ~U[2026-12-19 14:00:00.000000Z]

  defp facts(overrides) do
    Map.merge(
      %{
        kind: :publish,
        document_id: @id,
        expected_revision: @expected,
        withdrawal_condition: nil,
        comparable?: true,
        current_revision: @later,
        proven?: false,
        gone_since: nil,
        started_at: @now
      },
      Map.new(overrides)
    )
  end

  # A withdrawal with everything in its favour: a rule that still refuses it
  # refuses it for its own reason.
  defp withdrawal(condition, overrides \\ []) do
    facts(
      Keyword.merge(
        [
          kind: :withdraw,
          withdrawal_condition: condition,
          current_revision: nil,
          proven?: true,
          gone_since: DateTime.add(@now, -60, :second)
        ],
        overrides
      )
    )
  end

  defp judge(facts, answer) do
    %{state: state, reason: reason} = Judge.judge(facts, answer)
    {state, reason}
  end

  defp page(markers), do: {:page, 200, markers}

  describe "a publish or an edit" do
    for kind <- [:publish, :update] do
      test "#{kind}: each answer" do
        facts = facts(kind: unquote(kind))

        assert judge(facts, page([{@id, @expected}])) == {:verified, nil}
        assert judge(facts, page([{@id, @later}])) == {:verified, nil}
        assert judge(facts, page([{@id, @before}])) == {:stale, :older_revision}
        assert judge(facts, page([{@id, :withdrawn}])) == {:stale, :shows_withdrawn}
        assert judge(facts, page([])) == {:unsupported, :no_marker}
        assert judge(facts, page([{nil, :malformed}])) == {:unsupported, :bad_marker}
        assert judge(facts, page([{@id, :malformed}])) == {:unsupported, :bad_marker}
        assert judge(facts, page([{@other, @later}])) == {:unsupported, :other_document}
        assert judge(facts, {:page, 404, []}) == {:stale, :not_found}
        assert judge(facts, {:page, 410, []}) == {:stale, :not_found}
      end
    end

    test "compares to the millisecond, which is what a JavaScript date keeps" do
      assert judge(facts([]), page([{@id, ~U[2026-12-19 12:00:00.123Z]}])) == {:verified, nil}

      assert judge(facts([]), page([{@id, ~U[2026-12-19 12:00:00.122Z]}])) ==
               {:stale, :older_revision}
    end

    test "of several markers naming the document, the oldest decides" do
      both = [{@id, @later}, {@id, @before}]
      assert judge(facts([]), page(both)) == {:stale, :older_revision}
      assert judge(facts([]), page(Enum.reverse(both))) == {:stale, :older_revision}

      assert judge(facts([]), page([{@id, @expected}, {@id, :withdrawn}])) ==
               {:stale, :shows_withdrawn}

      assert judge(facts([]), page([{@id, @expected}, {@id, :malformed}])) ==
               {:unsupported, :bad_marker}
    end

    test "another document's marker beside this one's changes nothing" do
      assert judge(facts([]), page([{@other, @before}, {@id, @expected}])) == {:verified, nil}
    end

    test "a revision the document never had is refused, not taken as newer" do
      assert %{state: :unsupported, reason: :bad_marker, seen_revision: nil} =
               Judge.judge(facts([]), page([{@id, ~U[9999-01-01 00:00:00Z]}]))
    end

    test "a revision that is not strictly newer than those before it proves nothing" do
      facts = facts(comparable?: false)
      assert judge(facts, page([{@id, @expected}])) == {:unsupported, :ambiguous_revision}
      assert judge(facts, page([{@id, @later}])) == {:unsupported, :ambiguous_revision}
      assert judge(facts, page([{@id, @before}])) == {:stale, :older_revision}
    end

    test "records the revision it saw" do
      assert %{seen_revision: @before} = Judge.judge(facts([]), page([{@id, @before}]))
      assert %{seen_revision: nil} = Judge.judge(facts([]), page([{@other, @before}]))
    end
  end

  describe "a withdrawal" do
    for condition <- [:gone, :marker] do
      test "under #{condition}: the page still shows the document, or shows nothing" do
        facts = withdrawal(unquote(condition))

        assert judge(facts, page([{@id, @before}])) == {:stale, :still_shown}
        assert judge(facts, page([{@id, @expected}])) == {:stale, :still_shown}
        assert judge(facts, page([{@id, @later}])) == {:stale, :still_shown}
        assert judge(facts, page([{@id, :withdrawn}, {@id, @before}])) == {:stale, :still_shown}

        # The one this feature must never get wrong.
        assert judge(facts, page([])) == {:unsupported, :no_marker}
        assert judge(facts, page([{nil, :malformed}])) == {:unsupported, :bad_marker}
        assert judge(facts, page([{@id, :malformed}])) == {:unsupported, :bad_marker}
        assert judge(facts, page([{@other, :withdrawn}])) == {:unsupported, :other_document}
      end
    end

    test "the withdrawn marker counts where it was agreed, and only there" do
      assert judge(withdrawal(:marker), page([{@id, :withdrawn}])) == {:verified, nil}

      assert judge(withdrawal(:gone), page([{@id, :withdrawn}])) ==
               {:unsupported, :condition_not_agreed}
    end

    test "a 404 or 410 counts where it was agreed, at a proven address, seen twice" do
      for status <- [404, 410] do
        answer = {:page, status, []}

        assert judge(withdrawal(:gone), answer) == {:verified, nil}

        assert judge(withdrawal(:marker), answer) == {:unsupported, :condition_not_agreed}

        assert judge(withdrawal(:gone, proven?: false), answer) ==
                 {:unsupported, :address_never_seen}

        assert judge(withdrawal(:gone, gone_since: nil), answer) == {:unsupported, :gone_once}
      end
    end

    test "the second look comes at least 30 seconds after the first" do
      at = fn ms ->
        withdrawal(:gone, gone_since: DateTime.add(@now, -ms, :millisecond))
      end

      assert judge(at.(29_999), {:page, 404, []}) == {:unsupported, :gone_once}
      assert judge(at.(30_000), {:page, 404, []}) == {:verified, nil}
    end

    test "does not record a revision newer than the withdrawal itself" do
      assert %{state: :stale, seen_revision: nil} =
               Judge.judge(withdrawal(:gone), page([{@id, @later}]))
    end
  end

  test "any other answer is not one, whatever is being checked" do
    for facts <- [facts([]), facts(kind: :update), withdrawal(:gone), withdrawal(:marker)] do
      for status <- [301, 302, 304, 307, 308],
          do: assert(judge(facts, {:page, status, []}) == {:unsupported, :redirect})

      for status <- [201, 204, 206],
          do: assert(judge(facts, {:page, status, []}) == {:unsupported, :http_status})

      for status <- [400, 401, 403, 429, 451, 500, 502, 503],
          do: assert(judge(facts, {:page, status, []}) == {:unreachable, :http_status})

      for reason <- [:dns, :connection, :timeout, :blocked_address, :busy],
          do: assert(judge(facts, {:error, reason}) == {:unreachable, reason})
    end
  end

  describe "evidence/3" do
    test "is what the page last told about its address" do
      live = for kind <- [:publish, :update], do: facts(kind: kind)

      for facts <- live do
        evidence = &evidence(facts, &1)

        assert evidence.(page([{@id, @expected}])) == :shown
        assert evidence.(page([{@id, @before}])) == :shown
        assert evidence.(page([])) == :not_shown
        assert evidence.(page([{@other, @expected}])) == :not_shown
        assert evidence.(page([{@id, :withdrawn}])) == :not_shown
        assert evidence.(page([{@id, :malformed}])) == :not_shown
      end

      assert evidence(facts(comparable?: false), page([{@id, @expected}])) == :shown

      # Verified means gone here.
      withdrawal = withdrawal(:gone)
      assert Judge.judge(withdrawal, {:page, 404, []}).state == :verified
      assert evidence(withdrawal, {:page, 404, []}) == :not_shown
      assert evidence(withdrawal(:gone, gone_since: nil), {:page, 404, []}) == :not_shown
      assert evidence(withdrawal, page([{@id, @before}])) == :shown
    end

    test "is nothing when the page was not heard from, and only then" do
      for facts <- [facts([]), withdrawal(:gone)] do
        for status <- [401, 403, 429, 500, 502, 503, 599],
            do: assert(evidence(facts, {:page, status, []}) == nil)

        for reason <- [:dns, :connection, :timeout, :busy],
            do: assert(evidence(facts, {:error, reason}) == nil)

        for status <- [204, 301, 302, 400, 404, 410, 451],
            do: assert(evidence(facts, {:page, status, []}) == :not_shown)

        assert evidence(facts, {:error, :blocked_address}) == :not_shown
      end

      # A reason of a later release, read after a rollback.
      assert Judge.evidence(:publish, %{state: :unsupported, reason: :new}, 200) == :not_shown
    end

    defp evidence(facts, answer) do
      status = if match?({:page, _, _}, answer), do: elem(answer, 1)
      Judge.evidence(facts.kind, Judge.judge(facts, answer), status)
    end
  end
end
