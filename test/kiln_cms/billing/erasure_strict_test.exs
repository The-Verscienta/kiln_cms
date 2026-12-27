defmodule KilnCMS.Billing.ErasureStrictTest do
  @moduledoc """
  Erasure's paid-membership step, and its backfill (#3991), under strict
  tenancy (#419, the production default), where a tenant-less read or write of
  `Billing.Membership` is refused outright.

  Both read across every site and write each row in its own. The main suite
  compiles fail-open, where a tenant-less call would quietly have resolved the
  default org and passed, so this runs on the strict CI leg only.
  """
  use KilnCMS.DataCase, async: true

  @moduletag :strict_tenancy
  @moduletag :capture_log

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ErasureBackfill
  alias KilnCMS.Billing

  defp user(attrs) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "billing-strict-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp paid(user, slug) do
    org_id = org(slug).id
    n = System.unique_integer([:positive])

    tier =
      Billing.create_tier!(
        %{
          name: "Strict tier",
          slug: "strict-tier-#{n}",
          audience: hd(KilnCMS.CMS.Audiences.gated()),
          provider_price_id: "price_#{n}"
        },
        authorize?: false,
        tenant: org_id
      )

    Ash.Seed.seed!(
      Billing.Membership,
      %{
        org_id: org_id,
        user_id: user.id,
        tier_id: tier.id,
        status: :active,
        provider_subscription_id: "sub_#{n}"
      },
      tenant: org_id
    )
  end

  defp status(m),
    do: Billing.get_membership!(m.id, authorize?: false, tenant: m.org_id).status

  @tag :console_host_declared
  test "erasure cancels the account's memberships on every site" do
    member = user(%{})
    rows = [paid(member, "billing-strict-a"), paid(member, "billing-strict-b")]

    assert {:ok, _erased} = Accounts.anonymize_user(member, actor: user(%{role: :admin}))
    assert Enum.map(rows, &status/1) == [:canceled, :canceled]
  end

  test "the backfill cancels an erased account's memberships on every site" do
    member = user(%{anonymized_at: DateTime.utc_now()})
    rows = [paid(member, "billing-strict-c"), paid(member, "billing-strict-d")]

    assert %{billing_memberships: 2, failed: 0} = ErasureBackfill.run()
    assert Enum.map(rows, &status/1) == [:canceled, :canceled]
  end
end
