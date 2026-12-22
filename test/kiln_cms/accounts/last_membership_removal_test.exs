defmodule KilnCMS.Accounts.LastMembershipRemovalTest do
  @moduledoc """
  Removing an account's last membership (`OrgMembership.:destroy`) lowers its
  standing `User.role` to `:viewer` and ends a live temporary role below
  admin (`KilnCMS.Accounts.Changes.RevokeLegacyTier`).

  With no rows left the account is unaffiliated, and `KilnCMS.Accounts.Scoping`
  gives an unaffiliated account its `User.role` on the default org. Without the
  demotion, removing a legacy editor from the default site made them an editor
  there again.

  The concurrent removal of the last two rows is
  `KilnCMS.Accounts.LastMembershipRemovalRaceTest`.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.LegacyAffiliation
  alias KilnCMS.Accounts.LegacyAudiencesWorker
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.Accounts.SessionEviction
  alias KilnCMS.Accounts.User
  alias KilnCMS.Security
  alias KilnCMS.Security.AuthEvents

  # A second org exists in most tests, and the console-origin refusal (ADR
  # 0093) would refuse a platform admin's removal of a last membership; it has
  # its own tests in `KilnCMS.Accounts.ConsoleOriginTest`.
  @moduletag :console_host_declared
  @moduletag :capture_log

  defp uniq, do: System.unique_integer([:positive])
  defp default_org, do: Accounts.default_org_id()

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "last-membership-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp member!(user, org_id, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{organization_id: org_id, user_id: user.id, role: role}, attrs)
    )
  end

  defp remove!(membership, actor) do
    assert :ok = Accounts.remove_org_membership(membership, actor: actor, context: ctx())
  end

  defp ctx do
    conn =
      Plug.Test.conn(:get, "/")
      |> Map.put(:remote_ip, {203, 0, 113, 9})
      |> Plug.Conn.put_req_header("user-agent", "LastMembershipTest/1.0")

    AuthEvents.context(conn, default_org())
  end

  defp reload(user), do: Accounts.get_user!(user.id, authorize?: false)

  defp in_hours(n), do: DateTime.add(DateTime.utc_now(), n * 3_600)

  defp events(org_id, type) do
    [actor: user(:admin), tenant: org_id, page: [limit: 200]]
    |> Security.list_events!()
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  defp editor_rosters(org_id, user) do
    %{
      roster?: Enum.any?(Scoping.users_with_tier(org_id, [:editor, :admin]), &(&1.id == user.id)),
      has_tier?: Scoping.has_tier?(org_id, user.id, [:editor, :admin])
    }
  end

  describe "the last membership" do
    test "a legacy editor removed from the default site is a viewer there, not an editor" do
      admin = user(:admin)
      editor = user(:editor)
      membership = member!(editor, default_org(), :editor)

      remove!(membership, admin)

      editor = reload(editor)
      assert editor.role == :viewer
      assert Scoping.effective_tier(editor, default_org()) == :viewer
      assert Scoping.tier_source(editor, default_org()) |> elem(1) == :legacy
      assert editor_rosters(default_org(), editor) == %{roster?: false, has_tier?: false}
    end

    test "a legacy editor removed from their only other site gets no tier on the default one" do
      admin = user(:admin)
      site = org("last-membership")
      editor = user(:editor)
      membership = member!(editor, site.id, :editor)

      # Affiliated elsewhere: nothing on the default org while the row exists.
      assert Scoping.effective_tier(editor, default_org()) == :none

      remove!(membership, admin)

      editor = reload(editor)
      assert editor.role == :viewer
      assert Scoping.effective_tier(editor, default_org()) == :viewer
      assert editor_rosters(default_org(), editor) == %{roster?: false, has_tier?: false}
      assert Scoping.effective_tier(editor, site.id) == :none
    end

    test "a pending registration, the account's only row, takes the role down too" do
      admin = user(:admin)
      editor = user(:editor)
      row = member!(editor, default_org(), :viewer, %{status: :pending})

      remove!(row, admin)

      assert reload(editor).role == :viewer
      assert Scoping.effective_tier(reload(editor), default_org()) == :viewer
    end

    test "malformed field grants an earlier release stored do not stop it" do
      admin = user(:admin)

      editor =
        user(:editor, %{
          field_grants: %{"post" => "title"},
          field_read_grants: %{"post" => [42]}
        })

      membership = member!(editor, default_org(), :editor)

      remove!(membership, admin)

      editor = reload(editor)
      assert editor.role == :viewer
      assert editor.field_grants == %{"post" => "title"}

      assert Accounts.get_org_membership(editor.id, default_org(), authorize?: false) |> elem(0) ==
               :error
    end

    test "the shape check still refuses a write that sets malformed field grants" do
      admin = user(:admin)
      editor = user(:editor)

      assert {:error, %Ash.Error.Invalid{}} =
               Accounts.manage_user_access(editor, %{field_grants: %{"post" => "title"}},
                 actor: admin
               )
    end

    test "a live temporary role below admin ends with it" do
      admin = user(:admin)
      viewer = user(:viewer, %{granted_role: :editor, granted_role_expires_at: in_hours(2)})
      membership = member!(viewer, default_org(), :viewer)

      remove!(membership, admin)

      viewer = reload(viewer)
      assert viewer.granted_role == nil
      assert viewer.granted_role_expires_at == nil
      assert Scoping.effective_tier(viewer, default_org()) == :viewer
      assert editor_rosters(default_org(), viewer) == %{roster?: false, has_tier?: false}
    end

    test "an expired grant is left to the sweep: it grants nothing, and nothing is recorded" do
      admin = user(:admin)
      expired = DateTime.add(DateTime.utc_now(), -60)
      viewer = user(:viewer, %{granted_role: :editor, granted_role_expires_at: expired})
      membership = member!(viewer, default_org(), :viewer)

      remove!(membership, admin)

      assert Scoping.effective_tier(reload(viewer), default_org()) == :viewer

      refute Enum.any?(
               events(default_org(), :role_revoked),
               &(&1.target_id == viewer.id and &1.metadata["level"] == "platform")
             )
    end

    test "a standing platform admin keeps the platform role" do
      admin = user(:admin)
      other_admin = user(:admin)
      membership = member!(other_admin, default_org(), :admin)

      remove!(membership, admin)

      assert reload(other_admin).role == :admin
      assert Scoping.effective_tier(reload(other_admin), default_org()) == :admin
    end

    test "a temporary platform admin keeps the grant; the standing role under it drops" do
      admin = user(:admin)
      expires = in_hours(2)
      temp = user(:editor, %{granted_role: :admin, granted_role_expires_at: expires})
      membership = member!(temp, default_org(), :editor)

      remove!(membership, admin)

      temp = reload(temp)
      assert temp.role == :viewer
      assert temp.granted_role == :admin
      assert DateTime.compare(temp.granted_role_expires_at, expires) == :eq
      assert Scoping.effective_tier(temp, default_org()) == :admin

      # Once the grant runs out, a viewer, not the editor they were.
      lapsed = %{temp | granted_role_expires_at: DateTime.add(DateTime.utc_now(), -1)}
      assert Scoping.effective_tier(lapsed, default_org()) == :viewer
    end

    test "an erased account's row can still be removed, and nothing is written to it" do
      admin = user(:admin)
      erased = user(:editor)
      member!(erased, default_org(), :editor)
      erased = Accounts.anonymize_user!(erased, actor: admin)
      membership = Accounts.get_org_membership!(erased.id, default_org(), authorize?: false)

      remove!(membership, admin)

      assert reload(erased).role == :viewer
      assert Scoping.effective_tier(reload(erased), default_org()) == :none

      refute Enum.any?(
               events(default_org(), :role_revoked),
               &(&1.target_id == erased.id and &1.metadata["level"] == "platform")
             )
    end
  end

  describe "audiences left on the account" do
    test "are cleared with the last membership, so the boot job carries nothing" do
      admin = user(:admin)
      site = org("audiences-last")

      for org_id <- [site.id, default_org()] do
        reader = user(:viewer, %{audiences: [:member]})
        remove!(member!(reader, org_id, :viewer, %{audiences: [:member]}), admin)

        assert reload(reader).audiences == []
        assert :ok = LegacyAudiencesWorker.perform(%Oban.Job{})
        assert Accounts.list_memberships_for_user!(reader.id, authorize?: false) == []
        assert Scoping.audiences(reload(reader), default_org()) == []
      end
    end

    test "are cleared for a platform admin, whose role stays" do
      other_admin = user(:admin, %{audiences: [:member]})

      remove!(member!(other_admin, default_org(), :admin), user(:admin))

      assert %{role: :admin, audiences: []} = reload(other_admin)
    end

    test "stay while another membership is left" do
      site = org("audiences-not-last")
      reader = user(:viewer, %{audiences: [:member]})
      member!(reader, default_org(), :viewer)

      remove!(member!(reader, site.id, :viewer), user(:admin))

      assert reload(reader).audiences == [:member]
    end

    test "left by an earlier release are cleared by the boot job, not carried" do
      site = org("audiences-earlier")
      reader = user(:viewer)
      remove!(member!(reader, site.id, :viewer), user(:admin))

      # What the removal used to leave behind.
      reader
      |> reload()
      |> Accounts.manage_user_access!(%{audiences: [:member]}, authorize?: false)

      # Nor by any other caller of the carry, before that job has run.
      assert {:ok, %{audiences: []} = carried} =
               LegacyAffiliation.ensure_default_membership(reload(reader), authorize?: false)

      assert :ok = Accounts.remove_org_membership(carried, authorize?: false)

      reader
      |> reload()
      |> Accounts.manage_user_access!(%{audiences: [:member]}, authorize?: false)

      # Never a member anywhere: still carried.
      legacy = user(:viewer, %{audiences: [:member]})

      assert :ok = LegacyAudiencesWorker.perform(%Oban.Job{})

      assert reload(reader).audiences == []
      assert Accounts.list_memberships_for_user!(reader.id, authorize?: false) == []

      assert [%{audiences: [:member]}] =
               Accounts.list_memberships_for_user!(legacy.id, authorize?: false)
    end
  end

  describe "a membership that is not the last" do
    test "leaves the standing role as it was" do
      admin = user(:admin)
      site = org("not-last")
      editor = user(:editor)
      _default = member!(editor, default_org(), :editor)
      elsewhere = member!(editor, site.id, :editor)

      remove!(elsewhere, admin)

      assert reload(editor).role == :editor
      assert Scoping.effective_tier(reload(editor), default_org()) == :editor
      assert events(site.id, :role_revoked) |> Enum.map(& &1.metadata["level"]) == ["site"]
    end

    test "leaves a live grant below admin on the account" do
      admin = user(:admin)
      site = org("not-last-grant")
      viewer = user(:viewer, %{granted_role: :editor, granted_role_expires_at: in_hours(2)})
      _default = member!(viewer, default_org(), :viewer)
      elsewhere = member!(viewer, site.id, :viewer)

      remove!(elsewhere, admin)

      assert reload(viewer).granted_role == :editor
    end
  end

  describe "what the removal records" do
    test "the site's removal and the account's demotion, both in the removed row's org" do
      admin = user(:admin)
      site = org("audit")
      editor = user(:editor)
      viewer = user(:viewer, %{granted_role: :editor, granted_role_expires_at: in_hours(2)})

      remove!(member!(editor, site.id, :editor), admin)
      remove!(member!(viewer, site.id, :viewer), admin)

      revoked = events(site.id, :role_revoked)

      assert Enum.find(revoked, &(&1.target_id == editor.id and &1.metadata["level"] == "site")).metadata ==
               %{"role" => "editor", "level" => "site", "change" => "removed"}

      demoted =
        Enum.find(revoked, &(&1.target_id == editor.id and &1.metadata["level"] == "platform"))

      assert demoted.metadata == %{
               "role" => "editor",
               "level" => "platform",
               "change" => "demoted"
             }

      assert demoted.ip == "203.0.113.9"

      # A viewer has no standing role to lower; their live grant ends instead.
      assert [ended] =
               Enum.filter(
                 revoked,
                 &(&1.target_id == viewer.id and &1.metadata["level"] == "platform")
               )

      assert ended.metadata == %{
               "role" => "editor",
               "level" => "platform",
               "change" => "grant_revoked"
             }
    end

    test "nothing about the account's role when the row was not the last" do
      admin = user(:admin)
      site = org("audit-not-last")
      editor = user(:editor)
      _default = member!(editor, default_org(), :editor)

      remove!(member!(editor, site.id, :editor), admin)

      refute Enum.any?(events(site.id, :role_revoked), &(&1.metadata["level"] == "platform"))
    end

    test "the removed account's sessions are still evicted" do
      admin = user(:admin)
      editor = user(:editor)
      membership = member!(editor, default_org(), :editor)
      topic = SessionEviction.topic(editor.id)
      KilnCMSWeb.Endpoint.subscribe(topic)

      remove!(membership, admin)

      assert_receive %Phoenix.Socket.Broadcast{topic: ^topic, event: "disconnect"}, 2_000
    end
  end

  describe "who may remove" do
    test "an editor is refused, and the account keeps its role" do
      editor_actor = user(:editor)
      member!(editor_actor, default_org(), :editor)
      editor = user(:editor)
      membership = member!(editor, default_org(), :editor)

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.remove_org_membership(membership, actor: editor_actor)

      assert reload(editor).role == :editor
      assert Accounts.get_org_membership!(editor.id, default_org(), authorize?: false)
    end
  end
end
