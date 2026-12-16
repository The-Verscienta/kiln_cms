defmodule KilnCMS.Security.AudienceChangeEventTest do
  @moduledoc """
  `audiences_changed` (#3395): a membership's audiences changed, recorded in
  the membership's site log, in the write's transaction, by every writer —
  the audiences panel (`:change_audiences`), a membership edit (`:update`), a
  new membership (`:create`), the billing recompute and the legacy carry —
  each with its own `via`. Nothing for a write that left the set as it was,
  nor for erasure.

  `async: false`: the billing recompute reads instance-wide tier state.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.LegacyAffiliation
  alias KilnCMS.Accounts.SiteAudiences
  alias KilnCMS.Billing
  alias KilnCMS.Billing.Entitlements
  alias KilnCMS.Security
  alias KilnCMS.Security.AuthEvents

  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])
  defp default_org, do: Accounts.default_org_id()

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "aud-#{role}-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, audiences) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: default_org(),
      user_id: user.id,
      role: :viewer,
      audiences: audiences
    })
  end

  defp ctx do
    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> Plug.Conn.put_req_header("user-agent", "AudienceTest/1.0")

    AuthEvents.context(conn, default_org())
  end

  # The site's `audiences_changed` events, oldest first.
  defp events do
    Security.list_events!(%{type: :audiences_changed},
      actor: user(:admin),
      tenant: default_org(),
      page: [limit: 200]
    )
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.reverse()
  end

  describe "the audiences panel (:change_audiences)" do
    test "records who added and removed what, via console" do
      admin = user(:admin)
      subject = user(:viewer)
      member!(subject, [:public])

      assert {:ok, :updated} =
               SiteAudiences.change(subject, default_org(), [:public], [:member],
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events()
      assert event.actor_id == admin.id
      assert event.target_type == "user"
      assert event.target_id == subject.id
      assert event.org_id == default_org()
      assert event.ip == "203.0.113.9"

      assert event.metadata == %{
               "added" => "member",
               "removed" => "public",
               "audiences" => "member",
               "previous_audiences" => "public",
               "via" => "console"
             }
    end

    test "a membership-less account's first membership is the console's grant, not a legacy carry" do
      admin = user(:admin)
      # A legacy account: no membership, no account-wide audiences.
      subject = user(:viewer)

      assert {:ok, :created} =
               SiteAudiences.change(subject, default_org(), [], [:member],
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events()
      assert event.actor_id == admin.id

      assert event.metadata == %{
               "added" => "member",
               "audiences" => "member",
               "via" => "console"
             }
    end

    test "a save that changes nothing on the row as it stands records nothing" do
      admin = user(:admin)
      subject = user(:viewer)
      # Already holds what the stale page now ticks.
      member!(subject, [:member])

      assert {:ok, :updated} =
               SiteAudiences.change(subject, default_org(), [], [:member],
                 actor: admin,
                 context: ctx()
               )

      assert {:ok, :unchanged} =
               SiteAudiences.change(subject, default_org(), [:member], [:member],
                 actor: admin,
                 context: ctx()
               )

      assert events() == []
    end
  end

  describe "a membership edit (:update)" do
    test "records a change, via edit" do
      admin = user(:admin)
      subject = user(:viewer)
      membership = member!(subject, [:member])

      assert {:ok, _} =
               Accounts.update_org_membership(membership, %{audiences: []},
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events()
      assert event.actor_id == admin.id

      assert event.metadata == %{
               "removed" => "member",
               "previous_audiences" => "member",
               "via" => "edit"
             }
    end

    test "an edit that leaves the audiences alone records nothing" do
      admin = user(:admin)
      subject = user(:viewer)
      membership = member!(subject, [:member])

      assert {:ok, membership} =
               Accounts.update_org_membership(membership, %{role: :editor},
                 actor: admin,
                 context: ctx()
               )

      assert {:ok, _} =
               Accounts.update_org_membership(membership, %{audiences: [:member]},
                 actor: admin,
                 context: ctx()
               )

      assert events() == []
    end
  end

  describe "a new membership (:create)" do
    test "with audiences records them, via create" do
      admin = user(:admin)
      subject = user(:viewer)

      assert {:ok, _} =
               Accounts.create_org_membership(
                 %{
                   organization_id: default_org(),
                   user_id: subject.id,
                   role: :viewer,
                   audiences: [:member]
                 },
                 actor: admin,
                 context: ctx()
               )

      assert [event] = events()
      assert event.actor_id == admin.id
      assert event.target_id == subject.id

      assert event.metadata == %{
               "added" => "member",
               "audiences" => "member",
               "via" => "create"
             }
    end

    test "without audiences records nothing" do
      subject = user(:viewer)

      assert {:ok, _} =
               Accounts.create_org_membership(
                 %{organization_id: default_org(), user_id: subject.id, role: :viewer},
                 actor: user(:admin),
                 context: ctx()
               )

      assert events() == []
    end
  end

  describe "the legacy carry" do
    test "records the carried audiences once, via legacy_carry; an upsert onto the row already there records nothing" do
      subject = user(:viewer, %{audiences: [:member]})

      assert {:ok, _} = LegacyAffiliation.ensure_default_membership(subject, authorize?: false)
      assert {:ok, _} = LegacyAffiliation.ensure_default_membership(subject, authorize?: false)

      assert [event] = events()
      assert event.actor_id == nil
      assert event.metadata["via"] == "legacy_carry"
      assert event.metadata["added"] == "member"
    end
  end

  describe "the billing recompute" do
    setup do
      tier =
        Billing.create_tier!(
          %{
            name: "Supporter",
            slug: "supporter-#{uniq()}",
            audience: :member,
            provider_price_id: "price_#{uniq()}"
          },
          authorize?: false,
          tenant: default_org()
        )

      %{tier: tier}
    end

    test "records the change via billing, and a recompute that changes nothing records nothing",
         %{tier: tier} do
      subject = user(:viewer)
      member!(subject, [])

      Ash.Seed.seed!(Billing.Membership, %{
        org_id: default_org(),
        user_id: subject.id,
        tier_id: tier.id,
        status: :active
      })

      assert {:ok, _} = Entitlements.recompute(subject.id)
      assert {:ok, _} = Entitlements.recompute(subject.id)

      assert [event] = events()
      assert event.actor_id == nil
      assert event.target_id == subject.id

      assert event.metadata == %{
               "added" => "member",
               "audiences" => "member",
               "via" => "billing"
             }
    end

    test "a new row the recompute creates records via billing", %{tier: tier} do
      subject = user(:viewer)
      # A membership elsewhere, so the recompute creates the default-site row
      # rather than carrying a legacy account onto it.
      other =
        Ash.Seed.seed!(Accounts.Organization, %{name: "Other", slug: "aud-other-#{uniq()}"})

      Ash.Seed.seed!(Accounts.OrgMembership, %{
        organization_id: other.id,
        user_id: subject.id,
        role: :viewer
      })

      Ash.Seed.seed!(Billing.Membership, %{
        org_id: default_org(),
        user_id: subject.id,
        tier_id: tier.id,
        status: :active
      })

      assert {:ok, _} = Entitlements.recompute(subject.id)

      assert [event] = events()
      assert event.metadata["via"] == "billing"
      assert event.metadata["added"] == "member"
    end
  end

  describe "a long audience list" do
    alias KilnCMS.Security.Changes.RecordAudienceChange

    test "is cut at a name, with a count of the names left out" do
      max = KilnCMS.Security.Event.max_metadata_value()
      # 40 names of 9 characters: 399 characters joined, twice the cap.
      names = for n <- 1..40, do: "audience" <> <<?a + rem(n, 26)>>
      value = RecordAudienceChange.join(names)

      assert String.length(value) <= max
      [marker | kept] = value |> String.split(",") |> Enum.reverse()
      kept = Enum.reverse(kept)

      assert kept == Enum.take(names, length(kept))
      assert marker == "…+#{40 - length(kept)}"
      # As many whole names as fit: one more would not.
      assert String.length(
               Enum.join(Enum.take(names, length(kept) + 1), ",") <> ",…+#{40 - length(kept) - 1}"
             ) > max
    end

    test "a short list, or none, is kept whole" do
      assert RecordAudienceChange.join([:member, :public]) == "member,public"
      assert RecordAudienceChange.join([]) == nil
    end

    test "a name longer than the cap leaves only the count" do
      assert RecordAudienceChange.join([String.duplicate("x", 300), "y"]) == "…+2"
    end
  end

  describe "erasure" do
    test "clearing an erased account's audiences records nothing" do
      admin = user(:admin)
      subject = user(:viewer)
      member!(subject, [:member])

      assert {:ok, _} = Accounts.anonymize_user(subject, actor: admin, context: ctx())

      assert [%{audiences: []}] =
               Accounts.list_memberships_for_user!(subject.id, authorize?: false)

      assert events() == []
    end
  end
end
