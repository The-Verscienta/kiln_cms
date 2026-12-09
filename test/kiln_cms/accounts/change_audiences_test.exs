defmodule KilnCMS.Accounts.ChangeAudiencesTest do
  @moduledoc """
  `OrgMembership.:change_audiences` and `SiteAudiences.change/5` (#3394): a
  console save adds and removes only the boxes the admin changed, on the row as
  it stands, so a write committed after the page rendered is kept rather than
  overwritten by the page's stale copy. And only a standing platform admin may
  make it.
  """
  use KilnCMS.DataCase, async: false

  @moduletag :console_host_declared

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.Errors.AccountErased
  alias KilnCMS.Accounts.{OrgMembership, SiteAudiences, User}
  alias KilnCMS.CMS.Audiences
  alias KilnCMS.SystemActor

  @gated hd(Audiences.gated())

  defp default_org_id, do: Accounts.default_org_id()

  defp user(attrs \\ %{}) do
    Ash.Seed.seed!(
      User,
      Map.merge(
        %{
          email: "change-aud-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt("password123456"),
          confirmed_at: DateTime.utc_now(),
          role: :viewer
        },
        attrs
      )
    )
  end

  defp membership(user, attrs \\ %{}) do
    Ash.Seed.seed!(
      OrgMembership,
      Map.merge(%{organization_id: default_org_id(), user_id: user.id, role: :viewer}, attrs)
    )
  end

  defp admin, do: user(%{role: :admin})

  defp stored(user),
    do: Accounts.get_org_membership!(user.id, default_org_id(), authorize?: false).audiences

  describe "the action" do
    test "adds and removes on the row as it stands, not the struct the caller holds" do
      reader = user()
      stale = membership(reader)

      # Another admin's save commits after `stale` was read.
      {:ok, _} =
        Accounts.change_membership_audiences(stale, %{add: [@gated]}, actor: admin())

      {:ok, changed} =
        Accounts.change_membership_audiences(stale, %{add: [:public]}, actor: admin())

      assert changed.audiences == Enum.sort([@gated, :public])
      assert stored(reader) == Enum.sort([@gated, :public])
    end

    test "a removal does not put back what it never saw" do
      reader = user()
      stale = membership(reader, %{audiences: [@gated, :public]})

      {:ok, _} =
        Accounts.change_membership_audiences(stale, %{remove: [@gated]}, actor: admin())

      {:ok, _} =
        Accounts.change_membership_audiences(stale, %{remove: [:public]}, actor: admin())

      assert stored(reader) == []
    end

    test "refuses an audience that is not configured" do
      row = membership(user())

      assert {:error, %Ash.Error.Invalid{}} =
               Accounts.change_membership_audiences(row, %{add: [:nonsense]}, actor: admin())
    end

    test "refuses an erased account" do
      person = user()
      row = membership(person)
      Ash.Seed.update!(person, %{anonymized_at: DateTime.utc_now()})

      assert {:error, error} =
               Accounts.change_membership_audiences(row, %{add: [@gated]}, actor: admin())

      assert Enum.any?(error.errors, &match?(%AccountErased{}, &1))
      assert stored(person) == []
    end
  end

  describe "who may make it" do
    setup do
      reader = user()
      %{reader: reader, row: membership(reader)}
    end

    test "an admin of the site is refused", %{reader: reader, row: row} do
      site_admin = user()
      membership(site_admin, %{role: :admin})

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.change_membership_audiences(row, %{add: [@gated]}, actor: site_admin)

      assert stored(reader) == []
    end

    test "a temporary platform admin is refused", %{reader: reader, row: row} do
      temporary =
        user(%{
          granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), 6, :hour)
        })

      assert {:error, _refused} =
               Accounts.change_membership_audiences(row, %{add: [@gated]}, actor: temporary)

      assert stored(reader) == []
    end

    test "the account itself, waiting on its registration, is refused" do
      applicant = user()
      row = membership(applicant, %{status: :pending})

      assert {:error, %Ash.Error.Forbidden{}} =
               Accounts.change_membership_audiences(row, %{add: [@gated]}, actor: applicant)

      assert stored(applicant) == []
    end

    test "system actors are refused", %{reader: reader, row: row} do
      for subsystem <- [:registrations, :invitations, :billing] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 Accounts.change_membership_audiences(row, %{add: [@gated]},
                   actor: SystemActor.new(subsystem)
                 )
      end

      assert stored(reader) == []
    end
  end

  describe "SiteAudiences.change/5" do
    test "writes only the boxes changed, keeping a write made since the page rendered" do
      reader = user()
      membership(reader)

      # The page rendered with nothing ticked; another admin then ticked @gated.
      {:ok, :updated} = SiteAudiences.set(reader, default_org_id(), [@gated], actor: admin())

      # This page ticks :public, still showing @gated clear.
      assert {:ok, :updated} =
               SiteAudiences.change(reader, default_org_id(), [], [:public], actor: admin())

      assert stored(reader) == Enum.sort([@gated, :public])
    end

    test "an unchanged save writes nothing" do
      reader = user()
      row = membership(reader, %{audiences: [@gated]})

      assert {:ok, :unchanged} =
               SiteAudiences.change(reader, default_org_id(), [@gated], [@gated], actor: admin())

      after_save = Accounts.get_org_membership!(reader.id, default_org_id(), authorize?: false)
      assert after_save.updated_at == row.updated_at
    end

    test "an unchanged save on an account with no row here still creates one" do
      editor = user(%{role: :editor, audiences: [@gated]})

      assert {:ok, :created} =
               SiteAudiences.change(editor, default_org_id(), [@gated], [@gated], actor: admin())

      assert stored(editor) == [@gated]
    end
  end
end
