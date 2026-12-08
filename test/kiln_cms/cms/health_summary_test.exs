defmodule KilnCMS.CMS.HealthSummaryTest do
  @moduledoc """
  `KilnCMS.CMS.HealthSummary` reads at most 500 unhealthy records per type. The
  ones it keeps must be that type's worst, not whichever Postgres reached first
  (#3353).
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.CMS.HealthSummary

  # The module's per-type limit. It has no option to lower it, so the test
  # writes one more row than it reads.
  @per_type_limit 500

  defp uniq, do: System.unique_integer([:positive])
  defp org_id, do: KilnCMS.Accounts.default_org_id()

  defp admin do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "health-summary-#{uniq()}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: :admin
    })
  end

  defp days_ago(days), do: DateTime.add(DateTime.utc_now(), -days * 86_400, :second)

  # Seeded straight into its final state: 500 publishes through the workflow
  # would be the whole test's runtime, and the workflow is not under test.
  defp page(title, attrs) do
    Ash.Seed.seed!(
      KilnCMS.CMS.Page,
      Map.merge(
        %{title: title, slug: "health-summary-#{uniq()}", locale: "en", state: :published},
        attrs
      )
    )
  end

  defp overdue(title, published_days_ago) do
    page(title, %{review_after_days: 5, published_at: days_ago(published_days_ago)})
  end

  test "past the per-type limit, the worst list still leads with the worst records" do
    # A full limit's worth of mildly overdue pages, written first so an
    # unsorted read fills its 500 with them.
    for n <- 1..@per_type_limit, do: overdue("Mildly overdue #{n}", 40)

    # Written last: the most overdue review, and an expiry with no cadence at
    # all (a NULL `due_at`, which still outranks every overdue review).
    worst_overdue = overdue("Most overdue", 400)
    expired = page("Expired", %{expiry_action: :flag, unpublish_at: days_ago(1)})

    summary = HealthSummary.for_org(org_id(), admin(), 3)

    assert [first, second, third] = summary.worst
    assert {first.id, first.health} == {expired.id, :expired}
    assert {second.id, second.health} == {worst_overdue.id, :overdue}
    assert third.title =~ "Mildly overdue"

    # Still an "at least": the type hit its limit.
    assert summary.truncated?
    assert summary.counts.overdue == @per_type_limit - 1
  end

  test "under the limit nothing is truncated and every row is counted" do
    overdue("Overdue", 40)
    expired = page("Expired", %{expiry_action: :flag, unpublish_at: days_ago(1)})

    summary = HealthSummary.for_org(org_id(), admin())

    refute summary.truncated?
    assert summary.counts.overdue == 1
    assert [%{id: id} | _] = summary.worst
    assert id == expired.id
  end
end
