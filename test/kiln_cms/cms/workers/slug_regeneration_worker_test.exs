defmodule KilnCMS.CMS.Workers.SlugRegenerationWorkerTest do
  @moduledoc """
  `SlugRegenerationWorker` checks the admin who queued the run again when it
  runs: the renames are `authorize?: false` across the whole site, and a job
  can outlive its admin's standing (a restore brings back `oban_jobs` as they
  stood in the backup; an admin can be demoted or erased while it waits).
  """
  # Not async: it subscribes to `slug_regen:<org>` on the default org, which the
  # SlugRegenLive tests' drained jobs broadcast on too (and its own cancels would
  # reach their mounted pages).
  use KilnCMS.DataCase, async: false

  import KilnCMS.OrgFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.CMS
  alias KilnCMS.CMS.Workers.SlugRegenerationWorker

  @moduletag :capture_log

  defp user(role, attrs \\ %{}) do
    Ash.Seed.seed!(
      Accounts.User,
      Map.merge(
        %{
          email: "regen-worker-#{role}-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: role
        },
        attrs
      )
    )
  end

  defp org_id, do: Accounts.default_org_id()

  # A page whose slug no longer matches its title, so an `include_pinned` run
  # would rename it.
  defp stale_page(admin) do
    page = CMS.create_page!(%{title: "Regen Worker Before"}, actor: admin)
    CMS.update_page!(page, %{title: "Regen Worker After"}, actor: admin)
  end

  defp perform(actor_id) do
    Phoenix.PubSub.subscribe(KilnCMS.PubSub, SlugRegenerationWorker.topic(org_id()))

    SlugRegenerationWorker.perform(%Oban.Job{
      id: System.unique_integer([:positive]),
      args: %{
        "org_id" => org_id(),
        "kind" => "page",
        "include_pinned" => true,
        "actor_id" => actor_id
      }
    })
  end

  defp slug(page, admin), do: CMS.get_page!(page.id, actor: admin).slug

  test "an admin still admin of the site runs the renames" do
    admin = user(:admin)
    page = stale_page(admin)

    assert :ok = perform(admin.id)

    assert slug(page, admin) == "regen-worker-after"
    assert_received {:slug_regen_done, %{changed: 1}}
  end

  test "an admin held after a restore since: canceled, nothing renamed" do
    admin = user(:admin)
    page = stale_page(admin)
    held = Ash.Seed.update!(admin, %{hashed_password: RestoreHold.sentinel(DateTime.utc_now())})

    assert {:cancel, :held} = perform(held.id)

    assert slug(page, user(:admin)) == "regen-worker-before"
    assert_received {:slug_regen_canceled, :held}
    refute_received {:slug_regen_done, _summary}
  end

  test "an admin held and then approved runs the renames" do
    admin = user(:admin)
    page = stale_page(admin)
    Ash.Seed.update!(admin, %{hashed_password: RestoreHold.unusable_hash()})

    assert :ok = perform(admin.id)
    assert slug(page, admin) == "regen-worker-after"
  end

  test "an admin demoted since: canceled, nothing renamed" do
    admin = user(:admin)
    page = stale_page(admin)
    Ash.Seed.update!(admin, %{role: :editor})

    assert {:cancel, :not_an_admin} = perform(admin.id)

    assert slug(page, user(:admin)) == "regen-worker-before"
    assert_received {:slug_regen_canceled, :not_an_admin}
  end

  test "an admin whose tier can't be read: failed, nothing renamed, not called demoted" do
    page = stale_page(user(:admin))
    admin = user(:viewer)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org_id(),
      user_id: admin.id,
      role: :admin
    })

    assert KilnCMS.Test.FailingReads.error_reads(:org_membership, fn -> perform(admin.id) end) ==
             {:error,
              "could not read the account that started the run: KilnCMS.Accounts.Scoping.LookupError"}

    assert slug(page, user(:admin)) == "regen-worker-before"
    assert_received {:slug_regen_canceled, :actor_unreadable}

    assert :ok = perform(admin.id)
    assert slug(page, user(:admin)) == "regen-worker-after"
  end

  test "an admin of another site only: canceled, nothing renamed" do
    admin = user(:admin)
    page = stale_page(admin)
    other = user(:viewer)

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org("regen-worker-elsewhere").id,
      user_id: other.id,
      role: :admin
    })

    assert {:cancel, :not_an_admin} = perform(other.id)
    assert slug(page, admin) == "regen-worker-before"
  end

  test "an admin erased since: canceled, nothing renamed" do
    admin = user(:admin)
    page = stale_page(admin)
    Ash.Seed.update!(admin, %{anonymized_at: DateTime.utc_now()})

    assert {:cancel, :erased} = perform(admin.id)

    assert slug(page, user(:admin)) == "regen-worker-before"
    assert_received {:slug_regen_canceled, :erased}
  end

  test "an account deleted since, or none recorded: canceled, nothing renamed" do
    admin = user(:admin)
    page = stale_page(admin)

    assert {:cancel, :no_account} = perform(Ash.UUID.generate())
    assert_received {:slug_regen_canceled, :no_account}

    assert {:cancel, :no_actor} = perform(nil)
    assert_received {:slug_regen_canceled, :no_actor}

    assert slug(page, admin) == "regen-worker-before"
  end
end
