defmodule KilnCMS.Notifications.UnreadOnOtherSitesTest do
  @moduledoc """
  `KilnCMS.Notifications.unread_on_other_sites/2`: which other sites a user is
  told have unread notifications. It crosses tenants, so most of this is about
  who is told nothing.
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.OrgMembership
  alias KilnCMS.ConsoleOriginHelpers
  alias KilnCMS.Notifications

  @moduletag :console_host_declared

  setup do
    here = site("Clinic A")
    there = site("Clinic B")
    me = user()
    membership!(me, here, :editor)
    %{here: here, there: there, me: me}
  end

  defp unique, do: System.unique_integer([:positive])

  defp site(name),
    do: Ash.Seed.seed!(Accounts.Organization, %{name: name, slug: "other-#{unique()}"})

  defp user(role \\ :viewer) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "other-sites-#{unique()}@example.com",
      hashed_password: "unused",
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp membership!(user, org, role, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{user_id: user.id, organization_id: org.id, role: role}, attrs)
    )
  end

  defp notify(user, org_id, attrs \\ %{}) do
    Notifications.record_notification!(
      Map.merge(
        %{
          user_id: user.id,
          event: :comment_added,
          content_type: "page",
          content_id: Ecto.UUID.generate(),
          title: "The intro"
        },
        attrs
      ),
      tenant: org_id
    )
  end

  defp elsewhere(user, org) do
    case Notifications.unread_on_other_sites(user, org) do
      {:named, sites} -> Enum.map(sites, &{&1.org.name, &1.count})
      other -> other
    end
  end

  test "counts each other site's unread rows, by name, and never this one's", ctx do
    another = site("Annex")
    membership!(ctx.me, ctx.there, :editor)
    membership!(ctx.me, another, :admin)

    notify(ctx.me, ctx.here.id)
    for _ <- 1..2, do: notify(ctx.me, ctx.there.id)
    notify(ctx.me, another.id)

    assert elsewhere(ctx.me, ctx.here) == [{"Annex", 1}, {"Clinic B", 2}]
    assert elsewhere(ctx.me, ctx.there) == [{"Annex", 1}, {"Clinic A", 1}]
  end

  test "read rows don't count", ctx do
    membership!(ctx.me, ctx.there, :editor)
    row = notify(ctx.me, ctx.there.id)
    Notifications.mark_notification_read!(row, actor: ctx.me, tenant: ctx.there.id)

    assert elsewhere(ctx.me, ctx.here) == :none
  end

  test "somebody else's unread rows on a shared site don't count", ctx do
    membership!(ctx.me, ctx.there, :editor)
    colleague = user()
    membership!(colleague, ctx.there, :editor)
    notify(colleague, ctx.there.id)

    assert elsewhere(ctx.me, ctx.here) == :none
  end

  test "a removed member hears nothing, though their rows are still there", ctx do
    membership = membership!(ctx.me, ctx.there, :editor)
    notify(ctx.me, ctx.there.id)
    assert elsewhere(ctx.me, ctx.here) == [{"Clinic B", 1}]

    Accounts.remove_org_membership!(membership, authorize?: false)

    assert Notifications.unread_count(ctx.me, ctx.there.id) == 1
    assert elsewhere(ctx.me, ctx.here) == :none
  end

  test "a user with one site hears nothing", ctx do
    notify(ctx.me, ctx.here.id)
    # Rows on a site they were never a member of say nothing either.
    notify(ctx.me, ctx.there.id)

    assert elsewhere(ctx.me, ctx.here) == :none
  end

  for status <- [:pending, :rejected] do
    test "a #{status} membership says nothing", ctx do
      membership!(ctx.me, ctx.there, :editor, %{status: unquote(status)})
      notify(ctx.me, ctx.there.id)

      assert elsewhere(ctx.me, ctx.here) == :none
    end
  end

  test "only someone who can open that inbox now: temporary roles count while live", ctx do
    notify(ctx.me, ctx.there.id)
    membership = membership!(ctx.me, ctx.there, :viewer)
    assert elsewhere(ctx.me, ctx.here) == :none

    grant = fn seconds ->
      Ash.Seed.update!(membership, %{
        granted_role: :editor,
        granted_role_expires_at: DateTime.add(DateTime.utc_now(), seconds, :second)
      })
    end

    grant.(3600)
    assert elsewhere(ctx.me, ctx.here) == [{"Clinic B", 1}]

    grant.(-60)
    assert elsewhere(ctx.me, ctx.here) == :none
  end

  test "a platform admin hears only of sites they are a member of", ctx do
    admin = user(:admin)
    membership!(admin, ctx.here, :admin)
    notify(admin, ctx.there.id)
    assert elsewhere(admin, ctx.here) == :none

    membership!(admin, ctx.there, :viewer)
    assert elsewhere(admin, ctx.here) == [{"Clinic B", 1}]
  end

  describe "platform alerts on the default site" do
    setup ctx do
      default = Accounts.default_org()
      alert = %{content_type: Notifications.platform_alert_content_type(), event: :security_alert}
      %{default: default, alert: alert, here: ctx.here}
    end

    test "aren't counted twice for a platform admin", ctx do
      admin = user(:admin)
      membership!(admin, ctx.default, :admin)
      notify(admin, ctx.default.id, ctx.alert)

      assert Notifications.unread_platform_alert_count(admin, ctx.here) == 1
      assert elsewhere(admin, ctx.here) == :none

      notify(admin, ctx.default.id)
      assert elsewhere(admin, ctx.here) == [{ctx.default.name, 1}]
    end

    test "are counted for someone who is no longer one", ctx do
      membership!(ctx.me, ctx.default, :editor)
      notify(ctx.me, ctx.default.id, ctx.alert)

      assert Notifications.unread_platform_alert_count(ctx.me, ctx.here) == 0
      assert elsewhere(ctx.me, ctx.here) == [{ctx.default.name, 1}]
    end
  end

  test "names nothing and counts nothing while the console shares its origin", ctx do
    membership!(ctx.me, ctx.there, :editor)
    ConsoleOriginHelpers.forget_console_host()
    assert elsewhere(ctx.me, ctx.here) == :none

    notify(ctx.me, ctx.there.id)
    assert elsewhere(ctx.me, ctx.here) == :unnamed
  end
end
