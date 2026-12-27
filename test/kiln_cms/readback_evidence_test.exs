defmodule KilnCMS.ReadbackEvidenceTest do
  @moduledoc """
  When a 404 proves a withdrawal (#3951): only where the last thing anyone
  learned about that address is that it showed this document. Each test makes
  the page disappear, or move, before the withdrawal, and then has every look
  after it answered 404.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.ReadbackFixtures

  alias KilnCMS.CMS

  @unproven {:unsupported, [:address_never_seen]}
  @proven {:verified, [:gone_once, nil]}

  setup do
    stub_hook()
    admin = user(:admin)
    endpoint = endpoint!(admin)
    %{admin: admin, endpoint: endpoint, target: target!(endpoint, admin)}
  end

  # An edit whose check gets a look answered with each of `answers` in turn.
  defp edit!(page, ctx, answers, attrs \\ %{}) do
    title = "Edit #{System.unique_integer([:positive])}"
    page = CMS.update_page!(page, Map.put(attrs, :title, title), actor: ctx.admin)
    deliver()

    for answer <- answers do
      serve(answer)
      look(last_check(page))
    end

    page
  end

  # Withdraw it, and look twice at a 404, far enough apart to count.
  defp withdraw_to_404(page, ctx) do
    CMS.unpublish_page!(page, %{}, actor: ctx.admin)
    deliver()
    serve({404, ""})
    {_, check} = look(last_check(page))
    {_, check} = look(age_looks(check))
    assert %{kind: :withdraw, looks: 2} = check
    {check.state, check.observations |> Enum.map(& &1.reason) |> Enum.uniq()}
  end

  # Everything recorded so far is past its retention, in the order it happened.
  defp age_everything do
    back = -(CMS.ReadbackCheck.retention_days() + 1)

    for check <- checks() do
      at = DateTime.add(check.transitioned_at, back, :day)
      Ash.Seed.update!(check, %{transitioned_at: at, settled_at: at})
    end
  end

  defp prune do
    AshOban.schedule_and_run_triggers(CMS.ReadbackCheck,
      drain_queues?: true,
      with_recursion: true,
      with_scheduled: true
    )

    checks()
  end

  describe "a page seen gone while it was live" do
    test "stays unproven when the look that saw it is past its retention", ctx do
      page = ctx.admin |> verified_page!() |> edit!(ctx, [{404, ""}])
      age_everything()

      # Whatever each night leaves behind, it is never the sighting alone.
      for _night <- 1..3, do: refute(match?([%{state: :verified}], prune()))

      assert withdraw_to_404(page, ctx) == @unproven
    end

    test "stays unproven when a later edit was never looked at", ctx do
      page = ctx.admin |> verified_page!() |> edit!(ctx, [{404, ""}]) |> edit!(ctx, [])
      assert withdraw_to_404(page, ctx) == @unproven
    end

    test "stays unproven when a later edit's webhook was never delivered", ctx do
      page = ctx.admin |> verified_page!() |> edit!(ctx, [{404, ""}])
      stub_hook(500)
      page = edit!(page, ctx, [])
      assert %{state: :not_delivered} = last_check(page)
      stub_hook()
      assert withdraw_to_404(page, ctx) == @unproven
    end

    test "stays unproven when the looks after it only failed", ctx do
      for silence <- [
            {503, ""},
            {403, ""},
            {429, ""},
            &Req.Test.transport_error(&1, :timeout),
            &Req.Test.transport_error(&1, :econnrefused)
          ] do
        page = ctx.admin |> verified_page!() |> edit!(ctx, [{404, ""}, silence])
        assert withdraw_to_404(page, ctx) == @unproven
      end
    end

    test "is proven again once the page is back", ctx do
      page = ctx.admin |> verified_page!() |> edit!(ctx, [{404, ""}]) |> edit!(ctx, [])
      page |> shows() |> serve()
      {:ok, %{state: :verified}} = look(last_check(page))
      assert withdraw_to_404(page, ctx) == @proven
    end
  end

  describe "a page that last answered with something else while it was live" do
    @other "11111111-1111-4111-8111-111111111111@withdrawn"

    for {name, answer} <- [
          redirect: {301, ""},
          no_marker: {200, "<html><body>Moved</body></html>"},
          other_document: {200, ~s(<meta name="kiln-revision" content="#{@other}">)},
          legal: {451, ""}
        ] do
      test "#{name}: proves nothing", ctx do
        page = ctx.admin |> verified_page!() |> edit!(ctx, [unquote(answer)])
        assert withdraw_to_404(page, ctx) == @unproven
      end
    end
  end

  test "a page that last showed an older revision was there", ctx do
    page = verified_page!(ctx.admin)
    old = shows(page)
    page = edit!(page, ctx, [old, {503, ""}])
    assert withdraw_to_404(page, ctx) == @proven
  end

  describe "a page that moved away and back, unseen" do
    setup ctx do
      page = verified_page!(ctx.admin)
      slug = page.slug
      page = page |> edit!(ctx, [], %{slug: "#{slug}-b"}) |> edit!(ctx, [], %{slug: slug})
      %{page: page}
    end

    test "is not proven at its old address", ctx do
      assert withdraw_to_404(ctx.page, ctx) == @unproven
    end

    test "nor once the checks of the move are past their retention", ctx do
      age_everything()
      for _night <- 1..3, do: prune()
      assert withdraw_to_404(ctx.page, ctx) == @unproven
    end
  end

  test "a page taken down before, and never seen since, is not proven", ctx do
    page = verified_page!(ctx.admin)
    assert withdraw_to_404(page, ctx) == @proven
    page = CMS.publish_page!(CMS.get_page!(page.id, actor: ctx.admin), %{}, actor: ctx.admin)
    deliver()
    assert withdraw_to_404(page, ctx) == @unproven
  end

  test "an ordinary withdrawal still verifies long after the last edit", ctx do
    page = ctx.admin |> verified_page!() |> edit!(ctx, [])
    page |> shows() |> serve()
    {:ok, _} = look(last_check(page))

    age_everything()
    for _night <- 1..2, do: assert([%{kind: :update, state: :verified}] = prune())
    assert withdraw_to_404(page, ctx) == @proven
  end
end
