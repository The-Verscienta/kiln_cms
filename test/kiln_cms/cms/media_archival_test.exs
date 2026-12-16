defmodule KilnCMS.CMS.MediaArchivalTest do
  @moduledoc """
  MediaItem uses AshArchival: `destroy` soft-deletes (sets `archived_at`),
  hiding the item from the library while keeping the row and its storage blobs —
  so published content still pointing at it keeps working. `:restore` brings it
  back; `:purge` permanently removes it.
  """
  use KilnCMS.DataCase, async: true
  import Ecto.Query

  alias KilnCMS.CMS

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "media-arch-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp media(attrs \\ %{}) do
    Ash.Seed.seed!(
      KilnCMS.CMS.MediaItem,
      Map.merge(
        %{filename: "x.png", url: "/uploads/#{System.unique_integer([:positive])}"},
        attrs
      )
    )
  end

  defp archived_at(id) do
    KilnCMS.Repo.one(
      from m in "media_items",
        where: m.id == ^Ecto.UUID.dump!(id),
        select: m.archived_at
    )
  end

  test "destroying soft-deletes the item and excludes it from reads" do
    admin = user(:admin)
    item = media()

    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    # Hidden from the library, but the row is retained with archived_at stamped.
    assert {:error, _} = CMS.get_media_item(item.id, actor: admin)
    refute Enum.any?(CMS.list_media_items!(actor: admin), &(&1.id == item.id))
    assert archived_at(item.id)
  end

  test "trashed lists soft-deleted items and restore brings them back" do
    admin = user(:admin)
    item = media()
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    assert [trashed] = CMS.list_trashed_media_items!(actor: admin)
    assert trashed.id == item.id

    assert {:ok, _} = CMS.restore_media_item(trashed, actor: admin)
    refute archived_at(item.id)
    assert CMS.get_media_item!(item.id, actor: admin).id == item.id
  end

  test "purge permanently removes the row" do
    admin = user(:admin)
    item = media()
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [trashed] = CMS.list_trashed_media_items!(actor: admin)
    assert :ok = CMS.purge_media_item!(trashed, actor: admin)

    assert is_nil(
             KilnCMS.Repo.one(
               from m in "media_items", where: m.id == ^Ecto.UUID.dump!(item.id), select: m.id
             )
           )
  end

  # #2531: `:purge` ignored `archived_at`, so a held struct of an item
  # someone restored meanwhile hard-deleted a live one.
  test "purge of a held item someone restored is refused, and the item stays live" do
    admin = user(:admin)
    item = media()
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [held] = CMS.list_trashed_media_items!(actor: admin)
    assert {:ok, _} = CMS.restore_media_item(held, actor: admin)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             CMS.purge_media_item(held, actor: admin)

    assert CMS.get_media_item!(item.id, actor: admin).id == item.id
    refute archived_at(item.id)
  end

  # #2610: `:purge` also took any quarantined row, for the pipeline, so an
  # item trashed while quarantined and restored meanwhile could still be
  # hard-deleted from a stale trash page.
  test "purge of a held quarantined item someone restored is refused, and the item stays" do
    admin = user(:admin)
    item = media(%{quarantined: true})
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [held] = CMS.list_trashed_media_items!(actor: admin)
    assert {:ok, _} = CMS.restore_media_item(held, actor: admin)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             CMS.purge_media_item(held, actor: admin)

    assert CMS.get_media_item!(item.id, actor: admin).id == item.id
    refute archived_at(item.id)
  end

  test "purge of a trashed quarantined item removes the row" do
    admin = user(:admin)
    item = media(%{quarantined: true})
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [trashed] = CMS.list_trashed_media_items!(actor: admin)
    assert :ok = CMS.purge_media_item(trashed, actor: admin)

    assert is_nil(
             KilnCMS.Repo.one(
               from m in "media_items", where: m.id == ^Ecto.UUID.dump!(item.id), select: m.id
             )
           )
  end

  test "purge of an item that was never trashed is refused" do
    admin = user(:admin)
    item = media()

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             CMS.purge_media_item(item, actor: admin)

    assert CMS.get_media_item!(item.id, actor: admin).id == item.id
  end

  # #2611: `:restore` took any row, so a second restore of a held struct
  # "succeeded" on a live item.
  test "restore of a held item someone restored meanwhile is a stale record" do
    admin = user(:admin)
    item = media()
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [held] = CMS.list_trashed_media_items!(actor: admin)
    assert {:ok, _} = CMS.restore_media_item(held, actor: admin)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             CMS.restore_media_item(held, actor: admin)

    refute archived_at(item.id)
  end

  test "restore of a held item someone purged meanwhile is a stale record" do
    admin = user(:admin)
    item = media()
    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    [held] = CMS.list_trashed_media_items!(actor: admin)
    assert :ok = CMS.purge_media_item(held, actor: admin)

    assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
             CMS.restore_media_item(held, actor: admin)
  end

  # #2891: a drawer or API client holding the struct from before the trash
  # wrote into the trashed row, re-firing the documents that use it.
  describe "a held item someone trashed meanwhile (#2891)" do
    setup do
      admin = user(:admin)
      item = media(%{alt: "Before"})
      assert :ok = CMS.destroy_media_item!(item, actor: admin)
      %{admin: admin, item: item}
    end

    test ":update is a stale record and writes nothing", %{admin: admin, item: held} do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
               CMS.update_media_item(held, %{alt: "Into the trash"}, actor: admin)

      assert [%{alt: "Before"}] = CMS.list_trashed_media_items!(actor: admin)
    end

    test ":update_metadata is a stale record and writes nothing", %{admin: admin, item: held} do
      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
               CMS.update_media_item_metadata(held, %{alt: "Into the trash"}, actor: admin)

      assert [%{alt: "Before"}] = CMS.list_trashed_media_items!(actor: admin)
    end

    # A tag-only write changes no column of its own: it must still be refused,
    # not slip through as a no-op UPDATE that never consults the filter.
    test "a tag-only :update is a stale record and tags nothing", %{admin: admin, item: held} do
      name = "trash-#{System.unique_integer([:positive])}"
      tag = CMS.create_tag!(%{name: name, slug: name}, actor: admin)

      assert {:error, %Ash.Error.Invalid{errors: [%Ash.Error.Changes.StaleRecord{} | _]}} =
               CMS.update_media_item(held, %{add_tag_ids: [tag.id]}, actor: admin)

      assert [%{tags: []}] = CMS.list_trashed_media_items!(actor: admin, load: [:tags])
    end

    test "restore still brings it back, and it is editable again", %{admin: admin, item: held} do
      [trashed] = CMS.list_trashed_media_items!(actor: admin)
      assert {:ok, restored} = CMS.restore_media_item(trashed, actor: admin)

      assert {:ok, %{alt: "After"}} =
               CMS.update_media_item(restored, %{alt: "After"}, actor: admin)

      refute archived_at(held.id)
    end
  end

  test "delete, trash, and restore are admin-only" do
    editor = user(:editor)
    admin = user(:admin)
    item = media()

    refute CMS.can_destroy_media_item?(editor, item)
    assert CMS.can_destroy_media_item?(admin, item)

    assert :ok = CMS.destroy_media_item!(item, actor: admin)

    # The trash read filters to nothing for non-admins (and admins see the item).
    assert CMS.list_trashed_media_items!(actor: editor) == []
    assert [trashed] = CMS.list_trashed_media_items!(actor: admin)

    refute CMS.can_restore_media_item?(editor, trashed)
    refute CMS.can_purge_media_item?(editor, trashed)
  end
end
