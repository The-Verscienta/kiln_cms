defmodule KilnCMS.Security.UpdaterTest do
  @moduledoc """
  The updater actor and the policy check that admits it (ADR 0121).

  Pinned here, as `KilnCMS.SystemActorTest` pins them for the system actor:

    * `KilnCMS.Security.Checks.Updater` matches the struct with its
      credential and nothing else;
    * the actor resolves to no tier and no audience, so no check written for
      people can admit it;
    * the check is named by `UpgradeRequest` and `UpgradeReport` and by no
      other resource, and the rest of the system gives the updater exactly
      what it gives a caller with no actor at all.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.Test.Upgrades, only: [user: 1]

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Scoping
  alias KilnCMS.CMS
  alias KilnCMS.Security
  alias KilnCMS.Security.Checks.Updater, as: Check
  alias KilnCMS.Security.{Updater, UpgradeReport, UpgradeRequest}

  @credential "7b1e7a4c-0d5c-4a53-9d0e-5c6a1f0e1747"

  defp updater, do: Updater.new(@credential)
  defp tenant, do: Accounts.default_org_id()

  describe "new/1" do
    test "names its credential" do
      assert updater() == %Updater{credential_id: @credential}
    end

    test "cannot exist without one" do
      assert_raise ArgumentError, fn -> struct!(Updater, %{}) end
    end

    test "keeps the credential id in its canonical form, and refuses what is no uuid" do
      assert Updater.new(String.upcase(@credential)) == updater()

      for bad <- ["", "not-a-uuid", "7b1e7a4c0d5c4a539d0e5c6a1f0e17", "' OR 1=1 --"] do
        assert_raise ArgumentError, fn -> Updater.new(bad) end
      end
    end

    test "carries no :id and no :role" do
      # Load-bearing: `Scoping.affiliation/2` keys off `:id` and
      # `effective_tier/2` off `:role`. An actor with either could be admitted
      # by a check meant for people.
      assert updater() |> Map.from_struct() |> Map.keys() == [:credential_id]
    end
  end

  describe "the actor resolves to nothing on the people axes" do
    test "has no effective tier, in the default org or with no tenant" do
      assert Scoping.effective_tier(updater(), nil) == :none
      assert Scoping.effective_tier(updater(), tenant()) == :none
    end

    test "holds no audiences" do
      assert Scoping.audiences(updater(), nil) == []
      assert Scoping.audiences(updater(), tenant()) == []
    end

    test "is no platform admin" do
      refute Accounts.Checks.PlatformAdmin.match?(
               updater(),
               %{resource: UpgradeRequest, action: nil},
               []
             )
    end
  end

  describe "Checks.Updater" do
    test "matches the updater with its credential" do
      assert Check.match?(updater(), %{}, [])
    end

    test "matches nothing else" do
      refute Check.match?(nil, %{}, [])
      refute Check.match?(user(:admin), %{}, [])
      refute Check.match?(KilnCMS.SystemActor.new(:upgrades), %{}, [])
      refute Check.match?(Security.upgrades_system(), %{}, [])
      # A bare map shaped like one, and a struct with no credential.
      refute Check.match?(%{credential_id: @credential}, %{}, [])
      refute Check.match?(%Updater{credential_id: nil}, %{}, [])
    end
  end

  describe "what admits the updater" do
    # Every `{resource, action names}` whose policies name the check.
    defp admissions do
      for domain <- Application.fetch_env!(:kiln_cms, :ash_domains),
          resource <- Ash.Domain.Info.resources(domain),
          not Ash.Resource.Info.embedded?(resource),
          policy <- Ash.Policy.Info.policies(resource),
          Enum.any?(policy.policies, &(&1.check_module == Check)),
          uniq: true,
          do: {resource, policy.bypass? == true}
    end

    test "only the upgrade request and the upgrade report name the check, never in a bypass" do
      assert Enum.sort(admissions()) == [{UpgradeReport, false}, {UpgradeRequest, false}]
    end

    test "on those two, it is admitted to the open read, the claim and the report alone" do
      admitted =
        for resource <- [UpgradeRequest, UpgradeReport],
            action <- Ash.Resource.Info.actions(resource),
            admitted?(resource, action),
            do: {resource, action.name}

      assert Enum.sort(admitted) ==
               Enum.sort([
                 {UpgradeRequest, :open},
                 {UpgradeRequest, :claim},
                 {UpgradeReport, :report}
               ])
    end

    # A read is asked for real, and a refusal said aloud by
    # `authorize_with: :error`; a write is decided without touching a row.
    defp admitted?(resource, %{type: :read} = action) do
      result =
        resource
        |> Ash.Query.for_read(action.name, read_arguments(action), actor: updater())
        |> Ash.read(authorize_with: :error)

      not match?({:error, %Ash.Error.Forbidden{}}, result)
    end

    defp admitted?(resource, %{type: :create} = action) do
      Ash.can?({resource, action.name}, updater(), run_queries?: false, maybe_is: false)
    end

    defp admitted?(resource, %{type: :update} = action) do
      Ash.can?({struct(resource), action.name}, updater(), run_queries?: false, maybe_is: false)
    end

    defp read_arguments(%{name: :for_update}), do: %{id: @credential}
    defp read_arguments(_action), do: %{}
  end

  describe "the rest of the system gives it what it gives no actor" do
    setup do
      admin = user(:admin)

      draft =
        CMS.create_page!(
          %{title: "Updater draft", slug: "updater-draft-#{System.unique_integer([:positive])}"},
          actor: admin,
          tenant: tenant()
        )

      %{admin: admin, draft: draft}
    end

    test "content: no draft, and no write", %{draft: draft} do
      assert {:ok, pages} = CMS.list_pages(actor: updater(), tenant: tenant())
      refute draft.id in Enum.map(pages, & &1.id)

      assert {:ok, anonymous} = CMS.list_pages(actor: nil, tenant: tenant())
      assert Enum.map(pages, & &1.id) == Enum.map(anonymous, & &1.id)

      refute CMS.can_create_page?(updater(), %{title: "x", slug: "x"}, tenant: tenant())
      refute CMS.can_update_page?(updater(), draft, %{title: "y"}, tenant: tenant())
      refute CMS.can_destroy_page?(updater(), draft, tenant: tenant())
    end

    test "accounts, API keys and the security logs: nothing", %{admin: admin} do
      for {what, read} <- [
            users: &Accounts.list_users/1,
            api_keys: &Accounts.list_all_api_keys/1,
            memberships: &Accounts.list_org_memberships/1,
            security_events: fn opts ->
              Security.list_events(Keyword.put(opts, :tenant, tenant()))
            end,
            instance_events: fn opts -> Security.list_instance_events(opts) end,
            platform_alert_settings: fn opts -> Security.list_platform_alert_settings(opts) end
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 read.(actor: updater(), authorize_with: :error),
               "the updater read #{what}"
      end

      # The control: the same read answers a platform admin.
      assert {:ok, _users} = Accounts.list_users(actor: admin, authorize_with: :error)

      refute Security.can_save_platform_alert_settings?(updater(), %{disabled_kinds: []})

      refute Security.can_record_instance_event?(updater(), %{type: :upgrade_requested})
    end
  end
end
