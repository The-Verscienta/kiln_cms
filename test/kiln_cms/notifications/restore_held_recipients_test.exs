defmodule KilnCMS.Notifications.RestoreHeldRecipientsTest do
  @moduledoc """
  An account held after a database restore (`KilnCMS.Accounts.RestoreHold`)
  keeps its tier, but is nobody's recipient until a platform admin approves
  it: a restore can bring back an account whose access was removed after the
  backup, and a held account cannot sign in to read what it is sent.

  The rosters that pick who to notify leave it out
  (`Scoping.recipients_with_tier/2` and the notifiers on it, the mention
  roster, `wants?/2`), and the ones that answer "who has this tier" keep it
  (`Scoping.users_with_tier/2`: the `:user` field and assignee pickers).
  """
  use KilnCMS.DataCase, async: true

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.Notifications
  alias KilnCMS.Notifications.Registrations

  @moduletag :capture_log

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "held-recipient-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role,
          name: "Ada"
        },
        attrs
      )
    )
  end

  defp held(role), do: user(role, %{hashed_password: RestoreHold.sentinel(DateTime.utc_now())})
  defp approved(role), do: user(role, %{hashed_password: RestoreHold.unusable_hash()})

  defp ids(users), do: Enum.map(users, & &1.id)

  defp inbox(user), do: Notifications.notifications_for_user!(user.id, authorize?: false)

  describe "Accounts.mail_recipient/1" do
    test "skips a held account, by struct and by id" do
      account = held(:editor)

      assert {:skip, :held} = Accounts.mail_recipient(account)
      assert {:skip, :held} = Accounts.mail_recipient(account.id)
    end

    test "an approved account is mailable again" do
      account = approved(:editor)
      assert {:ok, %{id: id}} = Accounts.mail_recipient(account.id)
      assert id == account.id
    end

    test "an erased account still reads as erased, held or not" do
      account = user(:editor, %{anonymized_at: DateTime.utc_now()})
      assert {:skip, :erased} = Accounts.mail_recipient(account)
    end
  end

  describe "rosters" do
    test "recipients_with_tier/2 leaves a held admin out; users_with_tier/2 keeps it" do
      org = Accounts.default_org_id()
      held_admin = held(:admin)
      approved_admin = approved(:admin)

      recipients = ids(Scoping.recipients_with_tier(org, [:admin]))
      refute held_admin.id in recipients
      assert approved_admin.id in recipients

      tiered = ids(Scoping.users_with_tier(org, [:admin]))
      assert held_admin.id in tiered
      assert approved_admin.id in tiered
    end

    test "platform_admins/0 and site_member_admins/1 leave a held admin out" do
      held_admin = held(:admin)
      kept = user(:admin)

      admins = ids(Scoping.platform_admins())
      refute held_admin.id in admins
      assert kept.id in admins

      org = KilnCMS.OrgFixtures.org("held-member-admins")
      held_member = held(:viewer)
      member = user(:viewer)

      for account <- [held_member, member] do
        Ash.Seed.seed!(Accounts.OrgMembership, %{
          organization_id: org.id,
          user_id: account.id,
          role: :admin
        })
      end

      assert ids(Scoping.site_member_admins(org.id)) == [member.id]
    end

    test "the registration notice and webhook notices skip a held admin" do
      held_admin = held(:admin)
      kept = user(:admin)

      recipients = ids(Registrations.recipients(Accounts.default_org_id()))
      refute held_admin.id in recipients
      assert kept.id in recipients
    end

    test "a held account is not mentionable" do
      held_editor = held(:editor)
      editor = user(:editor)

      roster = ids(Notifications.mention_roster(nil, "page"))
      refute held_editor.id in roster
      assert editor.id in roster
    end
  end

  describe "the workflow notices" do
    test "a review request reaches the admins, not a held one" do
      held_admin = held(:admin)
      admin = user(:admin)
      editor = user(:editor)

      page =
        CMS.create_page!(
          %{title: "Held review", slug: "held-review-#{System.unique_integer([:positive])}"},
          actor: editor
        )

      CMS.submit_page_for_review!(page, %{}, actor: editor)
      KilnCMS.DataCase.drain_oban()

      assert inbox(held_admin) == []
      assert [%{event: :submitted_for_review}] = inbox(admin)
    end

    test "a held author hears nothing of a publish; an approved one does" do
      admin = user(:admin)

      for {hash, expected} <- [
            {RestoreHold.sentinel(DateTime.utc_now()), 0},
            {RestoreHold.unusable_hash(), 1}
          ] do
        author = user(:editor)

        page =
          CMS.create_page!(
            %{title: "Held author", slug: "held-author-#{System.unique_integer([:positive])}"},
            actor: author
          )

        # Held (or held and approved) after writing the page, as a restore
        # finds an author.
        Ash.Seed.update!(author, %{hashed_password: hash})

        CMS.publish_page!(page, %{}, actor: admin)
        KilnCMS.DataCase.drain_oban()

        assert length(inbox(author)) == expected
      end
    end
  end
end
