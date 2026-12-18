defmodule KilnCMSWeb.ApiKeyLiveTest do
  @moduledoc false
  use KilnCMSWeb.ConnCase, async: true

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User

  @password "password123456"

  defp authed_user(role) do
    email = "apikey-live-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    strategy = AshAuthentication.Info.strategy!(User, :password)

    {:ok, user} =
      AshAuthentication.Strategy.action(
        strategy,
        :sign_in,
        %{
          "email" => email,
          "password" => @password
        },
        []
      )

    user
  end

  defp log_in(conn, user) do
    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  describe "authorization" do
    test "anonymous users are redirected to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/api-keys")
    end

    test "editors are redirected away", %{conn: conn} do
      conn = log_in(conn, authed_user(:editor))

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/api-keys")
    end

    test "admins can load the page", %{conn: conn} do
      {:ok, _lv, html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/api-keys")
      assert html =~ "API keys"
      assert html =~ "Create a key"
    end
  end

  describe "mint + revoke" do
    test "admin mints a key and sees the plaintext once", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      html =
        lv
        |> form("#new-api-key-form", %{name: "marketing-site", user_id: admin.id, days: "90"})
        |> render_submit()

      # The one-time plaintext banner shows a kiln_-prefixed key.
      assert html =~ "won&#39;t be shown again" or html =~ "won't be shown again"
      assert html =~ "kiln_"
      assert html =~ "marketing-site"
    end

    # #1771: the owner select used to render only user options, so the browser
    # silently picked whoever `list_users!` returned first — an admin could mint
    # a key acting as the wrong account without noticing.
    test "the owner defaults to the signed-in admin, not the first listed user",
         %{conn: conn} do
      # Seeded first so it would lead an insertion-ordered list, and with an
      # email that would lead an alphabetical one.
      other =
        Ash.Seed.seed!(User, %{
          email: "aaa-first-#{System.unique_integer([:positive])}@example.com",
          hashed_password: Bcrypt.hash_pwd_salt(@password),
          confirmed_at: DateTime.utc_now(),
          role: :admin
        })

      admin = authed_user(:admin)
      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      # Exactly one owner option is selected, and it is the signed-in admin.
      doc = LazyHTML.from_fragment(html)
      selected = LazyHTML.query(doc, "#new-api-key-owner option[selected]")
      assert LazyHTML.attribute(selected, "value") == [admin.id]
      assert LazyHTML.text(selected) =~ "you"

      # The choice is still visible and explicit: the other user is offered.
      assert has_element?(lv, "#new-api-key-owner option[value='#{other.id}']")
      assert has_element?(lv, "#new-api-key-owner-hint")

      # Submitting without touching the select mints the key for the admin.
      lv
      |> form("#new-api-key-form", %{name: "default-owner", days: "30"})
      |> render_submit()

      [key] =
        KilnCMS.Accounts.list_all_api_keys!(actor: admin)
        |> Enum.filter(&(&1.name == "default-owner"))

      assert key.user_id == admin.id
    end

    test "minting for another user is an explicit choice that is honoured", %{conn: conn} do
      admin = authed_user(:admin)
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      lv
      |> form("#new-api-key-form", %{name: "for-editor", user_id: editor.id, days: "30"})
      |> render_submit()

      [key] =
        KilnCMS.Accounts.list_all_api_keys!(actor: admin)
        |> Enum.filter(&(&1.name == "for-editor"))

      assert key.user_id == editor.id
    end

    test "a blank owner is refused with a flash instead of crashing", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      html = render_submit(lv, "mint", %{"user_id" => "", "name" => "x", "days" => "30"})
      assert html =~ "Choose which user the key acts as"
    end

    test "a drafts-only key can be minted with a self-rotation window", %{conn: conn} do
      admin = authed_user(:admin)
      service = authed_user(:viewer)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      html =
        lv
        |> form("#new-api-key-form", %{
          name: "rotating",
          user_id: service.id,
          days: "30",
          access: "draft_write",
          rotate_days: "180"
        })
        |> render_submit()

      assert html =~ "Rotates itself until"

      [key] =
        Enum.filter(KilnCMS.Accounts.list_all_api_keys!(actor: admin), &(&1.name == "rotating"))

      assert DateTime.diff(key.rotatable_until, DateTime.utc_now(), :day) in 179..180
    end

    test "other scopes ignore the self-rotation field", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      lv
      |> form("#new-api-key-form", %{
        name: "plain",
        user_id: admin.id,
        days: "30",
        access: "read",
        rotate_days: "180"
      })
      |> render_submit()

      [key] =
        Enum.filter(KilnCMS.Accounts.list_all_api_keys!(actor: admin), &(&1.name == "plain"))

      assert is_nil(key.rotatable_until)
    end

    test "Live writes is offered only for Read + write, and marks the key", %{conn: conn} do
      admin = authed_user(:admin)
      editor = authed_user(:editor)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      refute has_element?(lv, "#new-api-key-live-writes")

      lv |> form("#new-api-key-form", %{access: "read_write"}) |> render_change()
      assert has_element?(lv, "#new-api-key-live-writes")

      lv |> form("#new-api-key-form", %{access: "draft_write"}) |> render_change()
      refute has_element?(lv, "#new-api-key-live-writes")

      lv |> form("#new-api-key-form", %{access: "read_write"}) |> render_change()

      lv
      |> form("#new-api-key-form", %{
        name: "assistant",
        user_id: editor.id,
        days: "30",
        access: "read_write",
        live_writes: "true"
      })
      |> render_submit()

      [key] =
        Enum.filter(KilnCMS.Accounts.list_all_api_keys!(actor: admin), &(&1.name == "assistant"))

      assert key.live_writes
      assert has_element?(lv, "#api-key-#{key.id}", "Live writes")

      assert [%{metadata: %{"live_writes" => true, "scope" => "read_write"}}] =
               [actor: admin, tenant: KilnCMS.Accounts.default_org_id()]
               |> KilnCMS.Security.list_events!()
               |> page()
               |> Enum.filter(&(&1.type == :api_key_created and &1.target_id == key.id))

      # The form starts over at the default scope.
      refute has_element?(lv, "#new-api-key-live-writes")
    end

    test "after a read + write mint the form shows Read with no Live writes option",
         %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      lv |> form("#new-api-key-form", %{access: "read_write"}) |> render_change()
      assert has_element?(lv, ~s(#new-api-key-form option[value="read_write"][selected]))

      lv
      |> form("#new-api-key-form", %{
        name: "writer",
        user_id: admin.id,
        days: "30",
        access: "read_write"
      })
      |> render_submit()

      assert has_element?(lv, ~s(#new-api-key-form option[value="read"][selected]))
      refute has_element?(lv, ~s(#new-api-key-form option[value="read_write"][selected]))
      refute has_element?(lv, "#new-api-key-live-writes")
    end

    test "a ticked Live writes on another scope grants nothing", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      render_submit(lv, "mint", %{
        "name" => "reader",
        "user_id" => admin.id,
        "days" => "30",
        "access" => "read",
        "live_writes" => "true"
      })

      [key] =
        Enum.filter(KilnCMS.Accounts.list_all_api_keys!(actor: admin), &(&1.name == "reader"))

      refute key.live_writes
      refute has_element?(lv, "#api-key-#{key.id}", "Live writes")
    end

    test "a key can be bound to its own networks at mint, and the list says so (#2494)", %{
      conn: conn
    } do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      lv
      |> form("#new-api-key-form", %{
        name: "bound",
        user_id: admin.id,
        days: "30",
        allowed_cidrs: "198.51.100.9/24\n2001:db8::/32"
      })
      |> render_submit()

      [key] =
        Enum.filter(KilnCMS.Accounts.list_all_api_keys!(actor: admin), &(&1.name == "bound"))

      assert key.allowed_cidrs == ["198.51.100.0/24", "2001:db8::/32"]
      assert has_element?(lv, "#api-key-#{key.id}", "2 networks")
    end

    test "a network the mint refuses is named, and no key is minted (#2494)", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      html =
        render_submit(lv, "mint", %{
          "name" => "too-wide",
          "user_id" => admin.id,
          "days" => "30",
          "allowed_cidrs" => "0.0.0.0/0"
        })

      assert html =~ "0.0.0.0/0 is too broad"

      assert [] =
               Enum.filter(
                 KilnCMS.Accounts.list_all_api_keys!(actor: admin),
                 &(&1.name == "too-wide")
               )
    end

    test "a key retired by rotation reads Rotated and its successor names it", %{conn: conn} do
      admin = authed_user(:admin)
      service = authed_user(:viewer)

      key =
        KilnCMS.Accounts.mint_api_key!(
          service.id,
          "svc",
          DateTime.add(DateTime.utc_now(), 7, :day),
          %{access: :draft_write, rotatable_until: DateTime.add(DateTime.utc_now(), 90, :day)},
          actor: admin
        )

      {:ok, actor} =
        KilnCMS.Accounts.actor_from_api_key(Ash.Resource.get_metadata(key, :plaintext_api_key))

      {:ok, successor} = KilnCMS.Accounts.rotate_api_key(actor: actor)
      # A successor starts unused (#2523).
      assert successor.last_used_at == nil

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      assert lv |> element("#api-key-#{key.id}") |> render() =~ "Rotated"
      refute lv |> element("#api-key-#{key.id}") |> render() =~ "Revoke<"

      assert lv |> element("#api-key-#{successor.id}") |> render() =~
               "Rotated from #{String.slice(key.id, 0, 8)}"
    end

    # #2523: "Never" until the key is used, then the date it last was.
    test "the list shows each key's last use", %{conn: conn} do
      admin = authed_user(:admin)

      key =
        KilnCMS.Accounts.mint_api_key!(
          admin.id,
          "used",
          DateTime.add(DateTime.utc_now(), 30, :day),
          actor: admin
        )

      {:ok, lv, html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")
      assert html =~ "Last used"
      assert lv |> element("#api-key-#{key.id}") |> render() =~ "Never"

      {:ok, actor} =
        KilnCMS.Accounts.actor_from_api_key(Ash.Resource.get_metadata(key, :plaintext_api_key))

      on_exit(fn -> KilnCMS.Accounts.ApiKeyUse.forget(key.id) end)
      :ok = KilnCMS.Accounts.ApiKeyUse.note(actor)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")
      row = lv |> element("#api-key-#{key.id}") |> render()
      refute row =~ "Never"
      assert row =~ Calendar.strftime(DateTime.utc_now(), "%Y-%m-%d")
      assert row =~ "Recorded at most once an hour."
    end

    test "admin revokes a key", %{conn: conn} do
      admin = authed_user(:admin)

      key =
        KilnCMS.Accounts.mint_api_key!(
          admin.id,
          "to-revoke",
          DateTime.add(DateTime.utc_now(), 30, :day),
          actor: admin
        )

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      html =
        lv
        |> element("#api-key-#{key.id} button", "Revoke")
        |> render_click()

      assert html =~ "Revoked"

      reloaded = KilnCMS.Accounts.get_api_key!(key.id, actor: admin)
      assert reloaded.revoked_at
    end
  end

  # A key a newer release minted with a scope this one does not know (#2604).
  describe "a scope this release does not know" do
    alias KilnCMS.NewerReleaseRows

    test "lists with its stored name and Not accepted, and can be revoked", %{conn: conn} do
      admin = authed_user(:admin)

      key =
        KilnCMS.Accounts.mint_api_key!(
          admin.id,
          "from-newer",
          DateTime.add(DateTime.utc_now(), 30, :day),
          actor: admin
        )

      NewerReleaseRows.api_key_scope!(key.id)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      row = lv |> element("#api-key-#{key.id}") |> render()
      assert row =~ "Unrecognized scope (#{NewerReleaseRows.unknown()})"
      assert row =~ "Not accepted"
      assert row =~ "does not sign in here"
      refute row =~ "Read-only"
      refute row =~ "Expired"

      html =
        lv
        |> element("#api-key-#{key.id} button", "Revoke")
        |> render_click()

      assert html =~ "Key revoked."
      assert lv |> element("#api-key-#{key.id}") |> render() =~ "Revoked"
      assert NewerReleaseRows.stored_row("api_keys", key.id)["revoked_at"]
    end

    test "an expired one reads Expired", %{conn: conn} do
      admin = authed_user(:admin)

      key =
        KilnCMS.Accounts.mint_api_key!(
          admin.id,
          "from-newer",
          DateTime.add(DateTime.utc_now(), -1, :minute),
          actor: admin
        )

      NewerReleaseRows.api_key_scope!(key.id)

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      row = lv |> element("#api-key-#{key.id}") |> render()
      assert row =~ "Expired"
      refute row =~ "Not accepted"
    end

    # An erased owner's key signs in on no release, so the "a release that
    # knows the scope will accept it again" hint would be false. The backfill
    # revokes such keys; until it runs, the row reads like any other key
    # refused for its owner.
    test "an erased owner's key is not offered as one a newer release accepts", %{conn: conn} do
      admin = authed_user(:admin)
      owner = authed_user(:editor)

      key =
        KilnCMS.Accounts.mint_api_key!(
          owner.id,
          "erased-owner",
          DateTime.add(DateTime.utc_now(), 30, :day),
          actor: admin
        )

      NewerReleaseRows.api_key_scope!(key.id)

      KilnCMS.Repo.query!("UPDATE users SET anonymized_at = now() WHERE id = $1", [
        Ecto.UUID.dump!(owner.id)
      ])

      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      row = lv |> element("#api-key-#{key.id}") |> render()
      refute row =~ "Not accepted"
      refute row =~ "will accept it again"
    end
  end

  describe "audit log (#2241)" do
    test "minting and revoking from the console records both, in this site's log", %{conn: conn} do
      admin = authed_user(:admin)
      {:ok, lv, _html} = conn |> log_in(admin) |> live(~p"/editor/api-keys")

      lv
      |> form("#new-api-key-form", %{name: "audited", user_id: admin.id, days: "30"})
      |> render_submit()

      org = KilnCMS.Accounts.default_org_id()
      list = fn -> KilnCMS.Security.list_events!(actor: admin, tenant: org) end

      assert [event] = Enum.filter(page(list.()), &(&1.type == :api_key_created))
      assert event.actor_id == admin.id
      assert event.org_id == org

      assert event.metadata == %{
               "name" => "audited",
               "scope" => "read",
               "live_writes" => false,
               "cidrs" => 0
             }

      key = hd(KilnCMS.Accounts.list_api_keys!(admin.id, actor: admin))
      render_click(lv, "revoke", %{"id" => key.id})

      assert [%{metadata: %{"name" => "audited"}}] =
               Enum.filter(page(list.()), &(&1.type == :api_key_revoked))
    end

    defp page(%{results: results}), do: results
    defp page(list) when is_list(list), do: list
  end
end
