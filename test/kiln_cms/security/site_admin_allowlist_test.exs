defmodule KilnCMS.Security.SiteAdminAllowlistTest do
  @moduledoc """
  The `SiteAdminAllowlist` resource (#2248): who may read and write it, the
  normalisation and the lock-out refusal on save, the audit events, and the
  operator's override, which may only widen or empty a list.

  Each test seeds its own site, so nothing here can leak a cached list into
  the default org another test is signing in to.
  """
  use KilnCMS.DataCase, async: true

  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.AdminAllowlistFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.CMS
  alias KilnCMS.CMS.SiteAdminAllowlist
  alias KilnCMS.Security
  alias KilnCMS.Security.AdminAllowlist
  alias KilnCMS.Security.AdminAllowlistLapseWorker

  @me {203, 0, 113, 7}

  setup do
    site = org("aal")
    %{site: site, admin: member!(user(:viewer), site, :admin)}
  end

  defp user(role) do
    Ash.Seed.seed!(Accounts.User, %{
      email: "aal-#{role}-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt("password123456"),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp member!(user, org, role) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      organization_id: org.id,
      user_id: user.id,
      role: role
    })

    user
  end

  # Saved and, when the save went pending (#2494), confirmed from the same
  # address: the list is in force afterwards. `hold/3` stops at pending.
  defp save(cidrs, actor, site, context \\ %{client_ip: @me}) do
    apply_admin_allowlist(%{cidrs: cidrs},
      actor: actor,
      tenant: site.id,
      context: context
    )
  end

  defp stored(site) do
    case CMS.list_site_admin_allowlist(
           actor: KilnCMS.SystemActor.new(:operator),
           tenant: site.id,
           authorize_with: :error
         ) do
      {:ok, [row]} -> row.cidrs
      {:ok, []} -> nil
    end
  end

  defp events(site, type) do
    Security.list_events!(actor: user(:admin), tenant: site.id, page: [limit: 50])
    |> then(fn
      %{results: results} -> results
      list -> list
    end)
    |> Enum.filter(&(&1.type == type))
  end

  defp messages(error), do: Exception.message(error)

  # The messages are fixed templates (the console maps them to translated
  # sentences); what they name travels in `vars`.
  defp cidrs_errors(%{errors: errors}) do
    for %{field: :cidrs} = error <- errors,
        do: {error.message, Map.new(Map.get(error, :vars) || [])}
  end

  describe "who may write it" do
    test "an editor, a viewer and an anonymous caller are refused, and nothing is stored", %{
      site: site
    } do
      for actor <- [
            member!(user(:viewer), site, :editor),
            member!(user(:viewer), site, :viewer),
            nil
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = save(["203.0.113.0/24"], actor, site)
      end

      assert stored(site) == nil
    end

    test "an admin of another site is refused here, and this site's list is unchanged", %{
      site: site,
      admin: admin
    } do
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site)

      other = org("aal-other")
      other_admin = member!(user(:viewer), other, :admin)

      assert {:error, %Ash.Error.Forbidden{}} = save(["198.51.100.0/24"], other_admin, site)
      assert stored(site) == ["203.0.113.0/24"]
    end

    test "editors and viewers cannot read it; the admin can", %{site: site, admin: admin} do
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site)

      for role <- [:editor, :viewer] do
        actor = member!(user(:viewer), site, role)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.list_site_admin_allowlist(
                   actor: actor,
                   tenant: site.id,
                   authorize_with: :error
                 )
      end

      assert {:ok, [%{cidrs: ["203.0.113.0/24"]}]} =
               CMS.list_site_admin_allowlist(actor: admin, tenant: site.id)
    end

    test "no one may destroy it, an admin included: off is an empty list", %{
      site: site,
      admin: admin
    } do
      assert {:ok, row} = save(["203.0.113.0/24"], admin, site)

      refute Ash.can?({row, :destroy}, admin, tenant: site.id)
      assert stored(site) == ["203.0.113.0/24"]
    end

    test "the lock-out check runs after the policy: an editor is told forbidden, not lockout",
         %{site: site} do
      editor = member!(user(:viewer), site, :editor)
      assert {:error, %Ash.Error.Forbidden{}} = save(["198.51.100.0/24"], editor, site)
    end
  end

  describe "saving" do
    test "entries are normalised, trimmed and de-duplicated, order kept", %{
      site: site,
      admin: admin
    } do
      assert {:ok, row} =
               save(
                 [" 203.0.113.7 ", "198.51.100.9/24", "::ffff:203.0.113.7", "2001:DB8::1/64"],
                 admin,
                 site
               )

      assert row.cidrs == ["203.0.113.7/32", "198.51.100.0/24", "2001:db8::/64"]
    end

    test "too broad, loopback and garbage are refused on :cidrs, naming the entry", %{
      site: site,
      admin: admin
    } do
      for {entry, message} <- [
            {"0.0.0.0/7", "%{entry} is too broad"},
            {"::1", "%{entry} includes loopback"},
            {"127.0.0.1", "%{entry} includes loopback"},
            {"office", "%{entry} is not an IP address or range"}
          ] do
        assert {:error, %Ash.Error.Invalid{} = error} =
                 save(["203.0.113.0/24", entry], admin, site)

        assert cidrs_errors(error) == [{message, %{entry: entry}}]
      end

      assert stored(site) == nil
    end

    test "more than #{SiteAdminAllowlist.max_entries()} entries is refused", %{
      site: site,
      admin: admin
    } do
      many =
        for n <- 0..SiteAdminAllowlist.max_entries(), do: "203.0.#{div(n, 256)}.#{rem(n, 256)}"

      assert {:error, %Ash.Error.Invalid{} = error} = save(["203.0.113.7" | many], admin, site)
      assert [{"at most %{max} entries", %{max: max}}] = cidrs_errors(error)
      assert max == SiteAdminAllowlist.max_entries()
      assert stored(site) == nil
    end

    test "duplicates don't count toward the cap", %{site: site, admin: admin} do
      max = SiteAdminAllowlist.max_entries()
      entries = for n <- 1..(max - 1), do: "203.0.#{div(n, 256)}.#{rem(n, 256)}"
      assert {:ok, _} = save(["203.0.113.7" | entries ++ entries], admin, site)
      assert length(stored(site)) == max
    end
  end

  describe "the lock-out check" do
    test "a list without the saver's address is refused, naming it; the row is unchanged", %{
      site: site,
      admin: admin
    } do
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site)

      assert {:error, %Ash.Error.Invalid{} = error} = save(["198.51.100.0/24"], admin, site)

      assert [{message, %{ip: "203.0.113.7"}}] = cidrs_errors(error)
      assert message =~ "doesn't include your current address, %{ip}"
      assert stored(site) == ["203.0.113.0/24"]
    end

    test "an unknown address refuses any non-empty list", %{site: site, admin: admin} do
      assert {:error, error} = save(["203.0.113.0/24"], admin, site, %{})
      assert messages(error) =~ "could not be determined"
      assert stored(site) == nil
    end

    test "untrusted forwarding refuses, even with the address on the list", %{
      site: site,
      admin: admin
    } do
      assert {:error, error} =
               save(["203.0.113.0/24"], admin, site, %{
                 client_ip: @me,
                 untrusted_forwarding?: true
               })

      assert messages(error) =~ "proxy's address"
      assert stored(site) == nil
    end

    test "a live connection whose client can't be told refuses any list but an empty one", %{
      site: site,
      admin: admin
    } do
      refused = %{client_ip: @me, socket_ip: :refused}
      assert {:error, error} = save(["203.0.113.0/24"], admin, site, refused)
      assert messages(error) =~ "TRUSTED_PROXY_HEADER"
      assert stored(site) == nil

      assert {:ok, _} = save(["203.0.113.0/24"], admin, site, %{refused | socket_ip: :unseen})
      assert {:ok, %{cidrs: []}} = save([], admin, site, refused)
    end

    test "both addresses must be admitted: a dual-stack mismatch is refused, naming both", %{
      site: site,
      admin: admin
    } do
      v6 = {0x2001, 0xDB8, 1, 2, 3, 4, 5, 6}

      assert {:error, error} =
               save(["203.0.113.0/24"], admin, site, %{client_ip: @me, socket_ip: v6})

      assert [{message, %{ip: "203.0.113.7", socket_ip: "2001:db8:1:2:3:4:5:6"}}] =
               cidrs_errors(error)

      assert message =~ "both of your current addresses"

      assert {:ok, row} =
               save(["203.0.113.0/24", "2001:db8:1:2::/64"], admin, site, %{
                 client_ip: @me,
                 socket_ip: v6
               })

      assert row.cidrs == ["203.0.113.0/24", "2001:db8:1:2::/64"]
    end

    test "an IPv4-mapped client is admitted by its IPv4 entry", %{site: site, admin: admin} do
      mapped = {0, 0, 0, 0, 0, 0xFFFF, 0xCB00, 0x7107}
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site, %{client_ip: mapped})
    end

    test "an empty list is always accepted: turning it off cannot lock anyone out", %{
      site: site,
      admin: admin
    } do
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site)
      assert {:ok, %{cidrs: []}} = save([], admin, site, %{untrusted_forwarding?: true})
    end
  end

  describe "the audit trail" do
    test "a save records admin_allowlist_changed with counts and state, never the entries", %{
      site: site,
      admin: admin
    } do
      assert {:ok, _} = save(["203.0.113.0/24", "198.51.100.0/24"], admin, site)
      assert {:ok, _} = save(["203.0.113.0/24", "192.0.2.0/24", "2001:db8::/32"], admin, site)
      assert {:ok, _} = save([], admin, site)

      events =
        site
        |> events(:admin_allowlist_changed)
        |> Enum.sort_by(& &1.metadata["count"], :desc)

      # Turning it on and removing an entry both narrow: each save is held,
      # then confirmed (#2494); turning it off applies at once.
      assert [
               %{"state" => "pending", "count" => 3, "added" => 2, "removed" => 1},
               %{"state" => "pending", "count" => 2, "added" => 2, "removed" => 0},
               %{"state" => "off", "count" => 0, "added" => 0, "removed" => 3}
             ] = Enum.map(events, &normalise_metadata/1)

      confirmed =
        site
        |> events(:admin_allowlist_confirmed)
        |> Enum.map(&normalise_metadata/1)
        |> Enum.sort_by(& &1["count"], :desc)

      assert [
               %{"state" => "on", "count" => 3, "added" => 2, "removed" => 1},
               %{"state" => "on", "count" => 2, "added" => 2, "removed" => 0}
             ] = confirmed

      assert Enum.all?(events, &(&1.actor_id == admin.id))
      refute inspect(Enum.map(events, & &1.metadata)) =~ "203.0.113"

      # One event per save: the generic org_setting_changed is replaced, not added.
      assert events(site, :org_setting_changed) == []
    end

    test "a refused save records nothing", %{site: site, admin: admin} do
      assert {:error, _} = save(["198.51.100.0/24"], admin, site)
      assert events(site, :admin_allowlist_changed) == []
    end
  end

  describe "Also restrict sign-in (#2493)" do
    defp save_with(attrs, actor, site) do
      apply_admin_allowlist(attrs,
        actor: actor,
        tenant: site.id,
        context: %{client_ip: @me}
      )
    end

    test "is on by default, and the gates' two surfaces then agree", %{site: site, admin: admin} do
      assert {:ok, row} = save(["203.0.113.0/24"], admin, site)
      assert row.restrict_sign_in == true

      assert {:on, _} = AdminAllowlist.policy(site.id, :console)
      assert {:on, _} = AdminAllowlist.policy(site.id, :sign_in)
    end

    test "turned off, sign-in is off for the gates while the console keeps the list", %{
      site: site,
      admin: admin
    } do
      assert {:ok, row} =
               save_with(%{cidrs: ["203.0.113.0/24"], restrict_sign_in: false}, admin, site)

      refute row.restrict_sign_in

      assert AdminAllowlist.policy(site.id, :sign_in) == :off
      assert {:on, [_]} = AdminAllowlist.policy(site.id, :console)
      assert {:on, [_]} = AdminAllowlist.policy(site.id)
      assert AdminAllowlist.check(site.id, {198, 51, 100, 9}, :sign_in) == :allowed
      assert AdminAllowlist.check(site.id, {198, 51, 100, 9}) == :not_listed
    end

    test "only an admin may change it", %{site: site, admin: admin} do
      assert {:ok, _} = save(["203.0.113.0/24"], admin, site)

      for actor <- [
            member!(user(:viewer), site, :editor),
            member!(user(:viewer), site, :viewer),
            nil
          ] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 save_with(%{cidrs: ["203.0.113.0/24"], restrict_sign_in: false}, actor, site)
      end

      assert {:on, _} = AdminAllowlist.policy(site.id, :sign_in)
    end

    test "a save that leaves it out turns it back on: every writer passes both", %{
      site: site,
      admin: admin
    } do
      assert {:ok, _} =
               save_with(%{cidrs: ["203.0.113.0/24"], restrict_sign_in: false}, admin, site)

      assert {:ok, row} = save(["203.0.113.0/24"], admin, site)
      assert row.restrict_sign_in == true
    end

    test "the audit event says whether sign-in is restricted", %{site: site, admin: admin} do
      assert {:ok, _} =
               save_with(%{cidrs: ["203.0.113.0/24"], restrict_sign_in: false}, admin, site)

      assert [event] = events(site, :admin_allowlist_changed)
      assert event.metadata["sign_in"] == "open"
      assert event.metadata["state"] == "pending"
      assert [confirmed] = events(site, :admin_allowlist_confirmed)
      assert confirmed.metadata["sign_in"] == "open"
    end
  end

  describe "the operator's override" do
    setup %{site: site, admin: admin} do
      {:ok, _} = save(["203.0.113.0/24"], admin, site)
      {:ok, [row]} = CMS.list_site_admin_allowlist(actor: admin, tenant: site.id)
      %{row: row}
    end

    defp override(row, site, args, actor \\ KilnCMS.SystemActor.new(:operator)),
      do: CMS.override_site_admin_allowlist(row, args, actor: actor, tenant: site.id)

    test "an admin is refused it, and so is any other system actor", %{
      site: site,
      admin: admin,
      row: row
    } do
      assert {:error, %Ash.Error.Forbidden{}} = override(row, site, %{clear: true}, admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               override(row, site, %{clear: true}, KilnCMS.SystemActor.new(:admin_allowlist))

      assert stored(site) == ["203.0.113.0/24"]
    end

    test "clear empties the list and records admin_allowlist_overridden", %{site: site, row: row} do
      assert {:ok, %{cidrs: []}} = override(row, site, %{clear: true})

      assert [event] = events(site, :admin_allowlist_overridden)
      assert normalise_metadata(event) == %{"change" => "cleared", "count" => 0}
      assert is_nil(event.actor_id)
      assert event.target_type == "organization"
      assert events(site, :admin_allowlist_changed) |> length() == 1
    end

    test "add widens an active list, normalised; an entry already listed is refused", %{
      site: site,
      row: row
    } do
      assert {:ok, row} = override(row, site, %{add: "198.51.100.9"})
      assert row.cidrs == ["203.0.113.0/24", "198.51.100.9/32"]
      assert {:error, %Ash.Error.Invalid{}} = override(row, site, %{add: "203.0.113.0/24"})
      assert stored(site) == ["203.0.113.0/24", "198.51.100.9/32"]

      assert [_] = events(site, :admin_allowlist_overridden)
    end

    test "add widens the list as stored now, not as the caller read it", %{
      site: site,
      admin: admin,
      row: stale
    } do
      # A console save lands between the operator reading the row and adding.
      assert {:ok, _} = save(["203.0.113.0/24", "192.0.2.0/24"], admin, site)

      assert {:ok, row} = override(stale, site, %{add: "198.51.100.9"})
      assert row.cidrs == ["203.0.113.0/24", "192.0.2.0/24", "198.51.100.9/32"]
      assert stored(site) == row.cidrs
    end

    test "add to a list that is off is refused: it would turn the list on", %{
      site: site,
      admin: admin
    } do
      assert {:ok, off} = save([], admin, site)
      assert {:error, error} = override(off, site, %{add: "198.51.100.9"})
      assert messages(error) =~ "off on this site"
      assert stored(site) == []
      assert events(site, :admin_allowlist_overridden) == []
    end

    test "both or neither argument is refused, and a bad entry is too", %{site: site, row: row} do
      assert {:error, _} = override(row, site, %{add: "198.51.100.9", clear: true})
      assert {:error, _} = override(row, site, %{})
      assert {:error, error} = override(row, site, %{add: "0.0.0.0/0"})
      assert messages(error) =~ "too broad"
      assert stored(site) == ["203.0.113.0/24"]
    end
  end

  describe "a narrowing save waits for a confirmation (#2494)" do
    @a "203.0.113.0/24"
    @b "198.51.100.0/24"

    # Saved only: a narrowing save stops at pending.
    defp hold(attrs, actor, site, context \\ %{client_ip: @me}) do
      CMS.save_site_admin_allowlist(attrs, actor: actor, tenant: site.id, context: context)
    end

    defp row!(site) do
      {:ok, [row]} =
        CMS.list_site_admin_allowlist(
          actor: KilnCMS.SystemActor.new(:operator),
          tenant: site.id,
          authorize_with: :error
        )

      row
    end

    # The live connection's address is the request's unless the context has one.
    defp confirm(site, actor, context, pending_at \\ :row) do
      context =
        if context[:client_ip],
          do: Map.put_new(context, :socket_ip, context.client_ip),
          else: context

      row = row!(site)
      at = if pending_at == :row, do: row.pending_at || DateTime.utc_now(), else: pending_at

      CMS.confirm_site_admin_allowlist(row, %{pending_at: at},
        actor: actor,
        tenant: site.id,
        context: context
      )
    end

    defp discard(site, actor),
      do: CMS.discard_site_admin_allowlist_pending(row!(site), actor: actor, tenant: site.id)

    defp lapse!(site) do
      past = DateTime.add(DateTime.utc_now(), -SiteAdminAllowlist.pending_window_seconds() - 1)

      KilnCMS.Repo.query!(
        "UPDATE site_admin_allowlist SET pending_at = $1 WHERE org_id = $2",
        [past, Ecto.UUID.dump!(site.id)]
      )
    end

    defp confirm_errors(%{errors: errors}),
      do: for(%{field: :pending_cidrs} = error <- errors, do: error.message)

    test "turning the list on is held: the gates keep the list off", %{site: site, admin: admin} do
      assert {:ok, row} = hold(%{cidrs: [@a]}, admin, site)

      assert row.cidrs == []
      assert row.pending_cidrs == [@a]
      assert row.pending_restrict_sign_in == true
      assert %{cidrs: [@a], expires_at: expires_at} = SiteAdminAllowlist.pending(row)
      assert DateTime.diff(expires_at, row.pending_at) == 600

      assert stored(site) == []
      assert AdminAllowlist.policy(site.id) == :off
      assert AdminAllowlist.check(site.id, {192, 0, 2, 1}) == :allowed
    end

    test "removing a network is held; a mixed add-and-remove is held whole", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a, @b], admin, site)

      assert {:ok, row} = hold(%{cidrs: [@a, "192.0.2.0/24"]}, admin, site)
      assert row.cidrs == [@a, @b]
      assert row.pending_cidrs == [@a, "192.0.2.0/24"]
      assert {:on, [_, _]} = AdminAllowlist.policy(site.id)
      assert AdminAllowlist.check(site.id, {198, 51, 100, 1}) == :allowed
      assert AdminAllowlist.check(site.id, {192, 0, 2, 1}) == :not_listed
    end

    test "widening applies at once, judged by containment, and drops a pending list", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a], admin, site)
      {:ok, _} = hold(%{cidrs: [@a, @b]}, admin, site)
      assert row!(site).pending_at == nil
      assert stored(site) == [@a, @b]

      # Narrow, then widen: the widening save applies and the pending list goes.
      {:ok, held} = hold(%{cidrs: [@a]}, admin, site)
      assert held.pending_at
      assert {:ok, row} = hold(%{cidrs: ["203.0.0.0/16", @b]}, admin, site)
      assert row.cidrs == ["203.0.0.0/16", @b]
      assert is_nil(row.pending_at) and is_nil(row.pending_cidrs)
    end

    test "splitting a range into its halves applies at once: nobody loses access (#3941)",
         %{site: site, admin: admin} do
      {:ok, _} = save(["203.0.112.0/23"], admin, site)
      assert {:ok, row} = hold(%{cidrs: ["203.0.112.0/24", @a]}, admin, site)
      assert is_nil(row.pending_at)
      assert row.cidrs == ["203.0.112.0/24", @a]

      # One address short of the whole is held.
      assert {:ok, row} = hold(%{cidrs: ["203.0.112.0/24", "203.0.113.0/25"]}, admin, site)
      assert row.pending_at
    end

    test "turning \"Also restrict sign-in\" on is held; turning it off is not", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save_with(%{cidrs: [@a], restrict_sign_in: false}, admin, site)

      assert {:ok, row} = hold(%{cidrs: [@a], restrict_sign_in: true}, admin, site)
      assert row.restrict_sign_in == false
      assert row.pending_restrict_sign_in == true
      assert AdminAllowlist.policy(site.id, :sign_in) == :off

      assert {:ok, row} = hold(%{cidrs: [@a], restrict_sign_in: false}, admin, site)
      assert is_nil(row.pending_at)
    end

    test "turning the list off applies at once and drops a pending list", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a], admin, site)
      {:ok, _} = hold(%{cidrs: ["203.0.113.7/32"]}, admin, site)

      assert {:ok, row} = hold(%{cidrs: []}, admin, site)
      assert row.cidrs == [] and is_nil(row.pending_at)
      assert AdminAllowlist.policy(site.id) == :off
    end

    test "a new narrowing save replaces the pending one and restarts the window", %{
      site: site,
      admin: admin
    } do
      {:ok, first} = hold(%{cidrs: [@a]}, admin, site)
      {:ok, second} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      assert second.pending_cidrs == ["203.0.113.0/25"]
      assert DateTime.compare(second.pending_at, first.pending_at) == :gt
    end

    test "the lock-out check still runs first: nothing is held", %{site: site, admin: admin} do
      assert {:error, _} = hold(%{cidrs: [@b]}, admin, site)
      assert stored(site) == nil
    end

    test "a pending list lapses after 10 minutes, on read", %{site: site, admin: admin} do
      {:ok, row} = hold(%{cidrs: [@a]}, admin, site)

      assert SiteAdminAllowlist.pending(row, DateTime.add(row.pending_at, 599)) != nil
      assert SiteAdminAllowlist.pending(row, DateTime.add(row.pending_at, 600)) == nil

      lapse!(site)
      assert SiteAdminAllowlist.pending(row!(site)) == nil
      assert {:error, error} = confirm(site, admin, %{client_ip: @me}, row.pending_at)
      assert [msg] = confirm_errors(error)
      assert msg =~ "no pending list"
      assert stored(site) == []
      assert events(site, :admin_allowlist_confirmed) == []
      # A refused confirm writes nothing; the sweep or the next write records it.
      assert lapses(site) == []
    end

    test "confirm needs the live connection's address, and checks it (#3941)", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)

      for {socket_ip, message} <- [
            {nil, "live connection was not given"},
            {{198, 51, 100, 7}, "the address of your live connection"}
          ] do
        assert {:error, error} =
                 confirm(site, admin, %{client_ip: @me, socket_ip: socket_ip})

        assert [msg] = confirm_errors(error)
        assert msg =~ message
      end

      assert stored(site) == []
      assert {:ok, _} = confirm(site, admin, %{client_ip: @me, socket_ip: :unseen})
      assert stored(site) == [@a]
    end

    test "a pending list judged against another active list is refused (#3941)", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a, @b], admin, site)

      for {sql, value} <- [
            {"cidrs = $1", [@a]},
            {"restrict_sign_in = $1", false},
            # A release without the column stores no hash.
            {"pending_active_hash = $1", nil},
            # And leaves the hash of the list before when it replaces one.
            {"pending_at = $1", DateTime.utc_now()}
          ] do
        {:ok, _} = save([@a, @b], admin, site)
        {:ok, held} = hold(%{cidrs: [@a]}, admin, site)
        assert SiteAdminAllowlist.judged_against_active?(held)

        KilnCMS.Repo.query!("UPDATE site_admin_allowlist SET #{sql} WHERE org_id = $2", [
          value,
          Ecto.UUID.dump!(site.id)
        ])

        active = stored(site)
        assert {:error, error} = confirm(site, admin, %{client_ip: @me})
        assert [msg] = confirm_errors(error)
        assert msg =~ "Save the new list again"
        assert stored(site) == active
      end
    end

    test "the hash ignores the order of the active list, and reads nothing else into it" do
      at = DateTime.utc_now()
      hash = SiteAdminAllowlist.active_hash([@a, @b], true, at)

      assert hash == SiteAdminAllowlist.active_hash([@b, @a], true, at)
      refute hash == SiteAdminAllowlist.active_hash([@a, @b], false, at)
      refute hash == SiteAdminAllowlist.active_hash([@a], true, at)
      refute hash == SiteAdminAllowlist.active_hash([@a, @b], true, DateTime.add(at, 1))
    end

    test "a save says whether it ended a list still waiting (#3941)", %{site: site, admin: admin} do
      {:ok, first} = hold(%{cidrs: [@a]}, admin, site)
      refute SiteAdminAllowlist.dropped_pending?(first)

      {:ok, second} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)
      assert SiteAdminAllowlist.dropped_pending?(second)

      {:ok, off} = hold(%{cidrs: []}, admin, site)
      assert SiteAdminAllowlist.dropped_pending?(off)

      # One that had lapsed was not waiting any more.
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)
      lapse!(site)
      {:ok, after_lapse} = hold(%{cidrs: [@a]}, admin, site)
      refute SiteAdminAllowlist.dropped_pending?(after_lapse)
    end

    test "any org admin may confirm from an admitted address; it applies and is recorded", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)
      # Warm the cache with the active "off".
      assert AdminAllowlist.policy(site.id) == :off

      other = member!(user(:viewer), site, :admin)
      assert {:ok, row} = confirm(site, other, %{client_ip: {203, 0, 113, 99}})

      assert row.cidrs == [@a]
      assert is_nil(row.pending_at) and is_nil(row.pending_cidrs)
      assert {:on, [_]} = AdminAllowlist.policy(site.id)

      assert [event] = events(site, :admin_allowlist_confirmed)
      assert event.actor_id == other.id

      assert normalise_metadata(event) == %{
               "state" => "on",
               "count" => 1,
               "added" => 1,
               "removed" => 0,
               "sign_in" => "restricted"
             }

      refute inspect(event.metadata) =~ "203.0.113"
    end

    test "confirming is refused to an editor, a viewer and the system", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)

      for actor <- [
            member!(user(:viewer), site, :editor),
            member!(user(:viewer), site, :viewer),
            KilnCMS.SystemActor.new(:admin_allowlist)
          ] do
        assert {:error, %Ash.Error.Forbidden{}} = confirm(site, actor, %{client_ip: @me})
      end

      assert stored(site) == []
      assert row!(site).pending_cidrs == [@a]
    end

    test "confirming from an address the new list leaves out is refused, naming it", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)

      assert {:error, error} = confirm(site, admin, %{client_ip: {198, 51, 100, 7}})
      assert [msg] = confirm_errors(error)
      assert msg =~ "doesn't include your current address"
      assert stored(site) == []
      assert events(site, :admin_allowlist_confirmed) == []
    end

    test "an unknown address or untrusted forwarding is refused", %{site: site, admin: admin} do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)

      assert {:error, error} = confirm(site, admin, %{})
      assert [msg] = confirm_errors(error)
      assert msg =~ "could not be determined"

      assert {:error, error} =
               confirm(site, admin, %{client_ip: @me, untrusted_forwarding?: true})

      assert [msg] = confirm_errors(error)
      assert msg =~ "proxy"

      assert {:error, error} = confirm(site, admin, %{client_ip: @me, socket_ip: :refused})
      assert [msg] = confirm_errors(error)
      assert msg =~ "proxy"
      assert stored(site) == []
    end

    test "a list replaced since the page loaded is not confirmed unseen", %{
      site: site,
      admin: admin
    } do
      {:ok, shown} = hold(%{cidrs: [@a]}, admin, site)
      {:ok, _replaced} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      assert {:error, error} = confirm(site, admin, %{client_ip: @me}, shown.pending_at)
      assert [msg] = confirm_errors(error)
      assert msg =~ "changed after this page loaded"
      assert stored(site) == []
    end

    test "with nothing pending, confirm is refused", %{site: site, admin: admin} do
      {:ok, _} = save([@a], admin, site)
      assert {:error, error} = confirm(site, admin, %{client_ip: @me})
      assert [msg] = confirm_errors(error)
      assert msg =~ "no pending list"
    end

    test "discard keeps the active list, is recorded, and is idempotent", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a], admin, site)
      {:ok, _} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      assert {:ok, row} = discard(site, admin)
      assert row.cidrs == [@a]
      assert is_nil(row.pending_at) and is_nil(row.pending_cidrs)

      assert [event] =
               site
               |> events(:admin_allowlist_changed)
               |> Enum.filter(&(&1.metadata["state"] == "discarded"))

      assert normalise_metadata(event)["count"] == 1

      assert {:ok, _} = discard(site, admin)

      assert [_] =
               site
               |> events(:admin_allowlist_changed)
               |> Enum.filter(&(&1.metadata["state"] == "discarded"))
    end

    test "discard is refused to an editor", %{site: site, admin: admin} do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)

      assert {:error, %Ash.Error.Forbidden{}} =
               discard(site, member!(user(:viewer), site, :editor))

      assert row!(site).pending_cidrs == [@a]
    end

    test "the operator's override drops a pending list", %{site: site, admin: admin} do
      {:ok, _} = save([@a], admin, site)
      {:ok, _} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      assert {:ok, row} =
               CMS.override_site_admin_allowlist(row!(site), %{add: @b},
                 actor: KilnCMS.SystemActor.new(:operator),
                 tenant: site.id
               )

      assert row.cidrs == [@a, @b]
      assert is_nil(row.pending_at) and is_nil(row.pending_cidrs)

      {:ok, _} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      assert {:ok, row} =
               CMS.override_site_admin_allowlist(row!(site), %{clear: true},
                 actor: KilnCMS.SystemActor.new(:operator),
                 tenant: site.id
               )

      assert row.cidrs == [] and is_nil(row.pending_at)
    end
  end

  describe "a lapse is recorded once (#3941)" do
    defp lapses(site) do
      site
      |> events(:admin_allowlist_changed)
      |> Enum.filter(&(&1.metadata["state"] == "lapsed"))
    end

    test "the sweep records it, clears the columns and leaves the active list", %{
      site: site,
      admin: admin
    } do
      {:ok, _} = save([@a], admin, site)
      {:ok, _} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)

      waiting = org("aal-waiting")
      {:ok, _} = hold(%{cidrs: [@a]}, member!(user(:viewer), waiting, :admin), waiting)

      # Still waiting: nothing to record.
      assert AdminAllowlistLapseWorker.sweep() == :ok
      assert row!(site).pending_cidrs == ["203.0.113.0/25"]

      lapse!(site)
      assert AdminAllowlistLapseWorker.sweep() == :ok
      assert AdminAllowlistLapseWorker.sweep() == :ok

      row = row!(site)
      assert row.cidrs == [@a]

      assert Map.take(row, Map.keys(SiteAdminAllowlist.no_pending())) ==
               SiteAdminAllowlist.no_pending()

      assert [event] = lapses(site)
      assert is_nil(event.actor_id)

      assert normalise_metadata(event) == %{
               "state" => "lapsed",
               "count" => 1,
               "added" => 1,
               "removed" => 1,
               "sign_in" => "restricted"
             }

      # Another site's list, still waiting, is untouched.
      assert row!(waiting).pending_cidrs == [@a]
      assert lapses(waiting) == []
    end

    test "a save, a discard and the operator's override record a lapse they clear", %{
      site: site,
      admin: admin
    } do
      operator = KilnCMS.SystemActor.new(:operator)

      writes = [
        fn -> hold(%{cidrs: ["203.0.113.0/26"]}, admin, site) end,
        fn -> hold(%{cidrs: ["203.0.0.0/16"]}, admin, site) end,
        fn -> discard(site, admin) end,
        fn ->
          CMS.override_site_admin_allowlist(row!(site), %{clear: true},
            actor: operator,
            tenant: site.id
          )
        end
      ]

      for {write, count} <- Enum.with_index(writes, 1) do
        {:ok, _} = save([@a], admin, site)
        {:ok, _} = hold(%{cidrs: ["203.0.113.0/25"]}, admin, site)
        lapse!(site)

        assert {:ok, _} = write.()
        assert length(lapses(site)) == count

        # The sweep finds nothing left to record.
        assert AdminAllowlistLapseWorker.sweep() == :ok
        assert length(lapses(site)) == count
      end

      discarded =
        site
        |> events(:admin_allowlist_changed)
        |> Enum.filter(&(&1.metadata["state"] == "discarded"))

      assert discarded == []
    end

    test "nobody but the system may list or lapse", %{site: site, admin: admin} do
      {:ok, _} = hold(%{cidrs: [@a]}, admin, site)
      lapse!(site)

      for actor <- [admin, user(:admin), nil, KilnCMS.SystemActor.new(:operator)] do
        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.lapse_site_admin_allowlist_pending(row!(site),
                   actor: actor,
                   tenant: site.id
                 )

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.list_lapsed_site_admin_allowlists(DateTime.utc_now(),
                   actor: actor,
                   authorize_with: :error
                 )
      end

      assert row!(site).pending_cidrs == [@a]
      assert lapses(site) == []
    end
  end

  describe "not an API surface" do
    test "absent from JSON:API, GraphQL and the MCP tools" do
      refute AshJsonApi.Resource in Spark.extensions(SiteAdminAllowlist)
      refute AshGraphql.Resource in Spark.extensions(SiteAdminAllowlist)
      refute Enum.any?(AshAi.Info.tools(KilnCMS.CMS), &(&1.resource == SiteAdminAllowlist))
    end
  end

  # Stored metadata comes back with string keys and, depending on the path,
  # integer or string values.
  defp normalise_metadata(%{metadata: metadata}), do: normalise_metadata(metadata)

  defp normalise_metadata(metadata) do
    Map.new(metadata, fn
      {key, value} when is_binary(value) ->
        case Integer.parse(value) do
          {int, ""} -> {key, int}
          _ -> {key, value}
        end

      pair ->
        pair
    end)
  end
end
