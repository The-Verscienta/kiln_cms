defmodule KilnCMS.CMS.SiteIndexNowTest do
  @moduledoc """
  `KilnCMS.CMS.SiteIndexNow` and `KilnCMS.CMS.IndexNowPending` (#2257): the
  key is generated once and kept across saves, rotates only on
  `regenerate_key`, and only an org admin reads or changes the setting. The
  queue is the pipeline's alone.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]

  alias KilnCMS.CMS

  defp user(role) do
    Ash.Seed.seed!(KilnCMS.Accounts.User, %{
      email: "sin-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  setup do
    %{org: org("indexnow-settings")}
  end

  test "an admin's first save generates a key; later saves keep it", %{org: org} do
    admin = user(:admin)

    first = CMS.save_site_index_now!(%{enabled: true}, actor: admin, tenant: org.id)
    assert first.key =~ ~r/\A[0-9a-f]{32}\z/

    off = CMS.save_site_index_now!(%{enabled: false}, actor: admin, tenant: org.id)
    on = CMS.save_site_index_now!(%{enabled: true}, actor: admin, tenant: org.id)

    assert off.key == first.key
    assert on.key == first.key
    assert on.enabled
  end

  test "regenerate_key replaces the key", %{org: org} do
    admin = user(:admin)
    row = CMS.save_site_index_now!(%{enabled: true}, actor: admin, tenant: org.id)

    rotated = CMS.regenerate_site_index_now_key!(row, actor: admin, tenant: org.id)
    assert rotated.key =~ ~r/\A[0-9a-f]{32}\z/
    refute rotated.key == row.key
  end

  test "an editor or viewer can neither read nor change the setting", %{org: org} do
    row = CMS.save_site_index_now!(%{enabled: true}, authorize?: false, tenant: org.id)

    for role <- [:editor, :viewer] do
      actor = user(role)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_site_index_now(%{enabled: false}, actor: actor, tenant: org.id)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.regenerate_site_index_now_key(row, actor: actor, tenant: org.id)

      assert {:ok, []} = CMS.list_site_index_now(actor: actor, tenant: org.id)
    end

    assert {:ok, []} = CMS.list_site_index_now(actor: nil, tenant: org.id)
  end

  test "an admin cannot write the submission status", %{org: org} do
    admin = user(:admin)
    row = CMS.save_site_index_now!(%{enabled: true}, actor: admin, tenant: org.id)

    assert {:error, %Ash.Error.Forbidden{}} =
             CMS.record_index_now_submission(row, %{last_outcome: :ok},
               actor: admin,
               tenant: org.id
             )
  end

  test "the queue: only the pipeline writes; an admin may read, an editor may not", %{org: org} do
    admin = user(:admin)
    url = "https://example.com/a"

    assert {:error, %Ash.Error.Forbidden{}} =
             CMS.enqueue_index_now_url(url, actor: admin, tenant: org.id)

    row = CMS.enqueue_index_now_url!(url, actor: KilnCMS.IndexNow.system(), tenant: org.id)
    # The upsert is the debounce: the same URL is one row.
    again = CMS.enqueue_index_now_url!(url, actor: KilnCMS.IndexNow.system(), tenant: org.id)
    assert again.id == row.id

    assert {:ok, [_]} = CMS.list_index_now_pending(actor: admin, tenant: org.id)
    assert {:ok, []} = CMS.list_index_now_pending(actor: user(:editor), tenant: org.id)

    # The cross-site scan is the sweeper's alone: an admin sees no site, not
    # even their own.
    assert {:ok, []} = CMS.list_index_now_pending_orgs(actor: admin)

    assert {:error, %Ash.Error.Forbidden{}} =
             CMS.list_index_now_pending_orgs(actor: admin, authorize_with: :error)

    assert %Ash.BulkResult{status: :error} =
             CMS.destroy_index_now_pending([row], actor: admin, tenant: org.id)
  end
end
