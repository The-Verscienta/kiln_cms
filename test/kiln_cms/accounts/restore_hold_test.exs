defmodule KilnCMS.Accounts.RestoreHoldTest do
  @moduledoc """
  The hold a database restore puts on staff accounts (`KilnCMS.Accounts.RestoreHold`):
  the sentinel itself, the `User` reads that filter it, the held-accounts
  list, and the last-admin guard that now counts only admins who can sign in.

  restore.sh writes the hold (a separate change); here it is written into
  `hashed_password` directly, as the script leaves it.
  """
  # The last-admin guard takes the instance-wide bootstrap advisory lock.
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Bootstrap
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Accounts.User

  @password "password123456"

  defp uniq, do: System.unique_integer([:positive])

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "held-#{uniq()}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  @held_at ~U[2026-12-01 09:30:15Z]

  defp hold!(user), do: Ash.Seed.update!(user, %{hashed_password: RestoreHold.sentinel(@held_at)})

  describe "the sentinel" do
    test "is no password: bcrypt refuses it without raising" do
      sentinel = RestoreHold.sentinel(@held_at)

      assert sentinel == "!kiln-restore-held:20261201T093015Z"
      assert byte_size(sentinel) <= RestoreHold.max_bytes()
      refute Bcrypt.verify_pass("anything", sentinel)
      refute Bcrypt.verify_pass("", sentinel)
    end

    test "held?/1 reads a user, a row map or the hash" do
      held = hold!(user(:editor))

      assert RestoreHold.held?(held)
      assert RestoreHold.held?(%{hashed_password: held.hashed_password})
      assert RestoreHold.held?(held.hashed_password)
      refute RestoreHold.held?(user(:editor))
      refute RestoreHold.held?(nil)
      refute RestoreHold.held?("$2b$12$notheld")
    end

    test "held_since/1 round-trips the timestamp, and is nil for garbage" do
      assert RestoreHold.held_since(hold!(user(:editor))) == @held_at
      assert RestoreHold.held_since(RestoreHold.prefix() <> "not-a-time") == nil
      assert RestoreHold.held_since(RestoreHold.prefix() <> "20261341T250000Z") == nil
      assert RestoreHold.held_since(user(:editor)) == nil
    end

    test "unusable_hash/0 is a bcrypt hash that is not held" do
      hash = RestoreHold.unusable_hash()

      assert String.starts_with?(hash, "$2")
      refute RestoreHold.held?(hash)
      refute Bcrypt.verify_pass("", hash)
    end

    test "the calculation agrees with held?/1" do
      held = hold!(user(:editor))
      free = user(:editor)

      assert Ash.load!(held, :restore_held?, authorize?: false).restore_held?
      refute Ash.load!(free, :restore_held?, authorize?: false).restore_held?
      assert RestoreHold.held_id?(held.id)
      refute RestoreHold.held_id?(free.id)
      refute RestoreHold.held_id?(Ash.UUID.generate())
      refute RestoreHold.held_id?("not-a-uuid")
    end
  end

  describe ":get_by_subject" do
    test "finds no held account, and a member as before" do
      held = hold!(user(:editor))
      member = user(:viewer)

      assert {:error, _not_found} =
               AshAuthentication.subject_to_user(AshAuthentication.user_to_subject(held), User)

      assert {:ok, %User{id: id}} =
               AshAuthentication.subject_to_user(AshAuthentication.user_to_subject(member), User)

      assert id == member.id
    end
  end

  describe "API keys" do
    test "a held account's key signs in as nothing; a member's as before" do
      admin = user(:admin)
      expires = DateTime.add(DateTime.utc_now(), 7, :day)
      editor = user(:editor)
      member = user(:viewer)

      held_key = Accounts.mint_api_key!(editor.id, "held", expires, %{}, actor: admin)
      member_key = Accounts.mint_api_key!(member.id, "member", expires, %{}, actor: admin)
      hold!(editor)

      plaintext = &Ash.Resource.get_metadata(&1, :plaintext_api_key)

      assert :error = Accounts.actor_from_api_key(plaintext.(held_key))
      assert {:ok, %User{}} = Accounts.actor_from_api_key(plaintext.(member_key))
    end
  end

  describe ":restore_held_accounts" do
    test "lists and counts held, unerased accounts for a platform admin" do
      admin = user(:admin)
      held = hold!(user(:editor))
      _erased = hold!(user(:editor, %{anonymized_at: DateTime.utc_now()}))
      _free = user(:editor)

      assert %{results: [%User{id: id}], count: 1} =
               Accounts.list_restore_held_accounts!(actor: admin, page: [limit: 10, count: true])

      assert id == held.id
    end

    # A read policy filters: `forbid_if always()` leaves nobody but the admin
    # bypass anything to see, the held account's own row included.
    test "shows an editor, and a held account itself, nothing" do
      held = hold!(user(:editor))

      assert %{results: []} =
               Accounts.list_restore_held_accounts!(actor: user(:editor), page: [limit: 10])

      assert %{results: []} = Accounts.list_restore_held_accounts!(actor: held, page: [limit: 10])

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.list_restore_held_accounts(
                 actor: user(:editor),
                 page: [limit: 10],
                 authorize_with: :error
               )
    end
  end

  describe "/setup" do
    # `bootstrapped?/0` must never ask about holds: a drill holds every admin,
    # and an instance whose admins are all held would otherwise reopen the
    # anonymous first-run wizard.
    test "stays closed when every admin is held" do
      hold!(user(:admin))

      assert Bootstrap.bootstrapped?()
    end
  end

  describe "the last usable admin" do
    test "the kept admin cannot demote themselves while every other admin is held" do
      kept = user(:admin)
      hold!(user(:admin))

      assert {:error, error} = Accounts.manage_user_access(kept, %{role: :editor}, actor: kept)
      assert Exception.message(error) =~ "no admin who can sign in"
      assert Accounts.get_user!(kept.id, authorize?: false).role == :admin
    end

    test "nor erase themselves" do
      kept = user(:admin)
      hold!(user(:admin))

      assert {:error, error} = Accounts.anonymize_user(kept, actor: kept)
      assert Exception.message(error) =~ "no admin who can sign in"
    end

    test "an erased admin is not the other one" do
      kept = user(:admin)
      user(:admin, %{anonymized_at: DateTime.utc_now()})

      assert {:error, error} = Accounts.manage_user_access(kept, %{role: :editor}, actor: kept)
      assert Exception.message(error) =~ "no admin who can sign in"
    end

    test "the kept admin can step down once a held admin is approved" do
      kept = user(:admin)
      other = hold!(user(:admin))

      assert {:ok, _approved} = Accounts.approve_restore_hold(other, actor: kept)
      assert {:ok, demoted} = Accounts.manage_user_access(kept, %{role: :editor}, actor: kept)
      assert demoted.role == :editor
    end

    test "the kept admin can demote or erase a held admin" do
      kept = user(:admin)
      held_one = hold!(user(:admin))
      held_two = hold!(user(:admin))

      assert {:ok, demoted} = Accounts.manage_user_access(held_one, %{role: :editor}, actor: kept)
      assert demoted.role == :editor

      assert {:ok, erased} = Accounts.anonymize_user(held_two, actor: kept)
      assert %DateTime{} = erased.anonymized_at
    end
  end
end
