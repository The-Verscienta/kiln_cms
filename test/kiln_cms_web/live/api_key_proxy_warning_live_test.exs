defmodule KilnCMSWeb.ApiKeyProxyWarningLiveTest do
  @moduledoc """
  The API key form's proxy warning (#3942): shown while the form names
  networks and the request carries a forwarding header this deployment does
  not trust. It warns and never blocks the mint.

  `async: false`: the client-address settings are application config.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User

  @moduletag :capture_log
  @password "password123456"
  @warning "#new-api-key-proxy-warning"

  setup do
    for key <- [:trusted_proxies, :client_ip_header] do
      previous = Application.fetch_env(:kiln_cms, key)
      Application.delete_env(:kiln_cms, key)

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:kiln_cms, key, value)
          :error -> Application.delete_env(:kiln_cms, key)
        end
      end)
    end

    %{admin: admin()}
  end

  defp seed(role) do
    Ash.Seed.seed!(User, %{
      email: "akpw-#{System.unique_integer([:positive])}@example.com",
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })
  end

  defp admin do
    email = to_string(seed(:admin).email)

    {:ok, user} =
      User
      |> AshAuthentication.Info.strategy!(:password)
      |> AshAuthentication.Strategy.action(
        :sign_in,
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp open(conn, admin, headers) do
    conn =
      Enum.reduce(headers, conn, fn {name, value}, conn -> put_req_header(conn, name, value) end)

    {:ok, lv, _html} =
      conn
      |> Phoenix.ConnTest.init_test_session(%{})
      |> AshAuthentication.Plug.Helpers.store_in_session(admin)
      |> live(~p"/editor/api-keys")

    lv
  end

  defp type_networks(lv, text),
    do: lv |> form("#new-api-key-form", %{allowed_cidrs: text}) |> render_change()

  test "appears when the form names a network, names both settings and links the guide", %{
    conn: conn,
    admin: admin
  } do
    lv = open(conn, admin, [{"x-forwarded-for", "198.51.100.1"}])
    refute has_element?(lv, @warning)

    type_networks(lv, "198.51.100.0/24")
    assert has_element?(lv, @warning, "TRUSTED_PROXIES")
    assert has_element?(lv, @warning, "CLIENT_IP_HEADER")

    guide =
      KilnCMSWeb.CoreComponents.docs_url("deploy-platforms.md#client-addresses-and-rate-limiting")

    assert has_element?(lv, ~s|#{@warning} a[href="#{guide}"][target="_blank"]|)

    # Blank again, or only separators: the key would work from anywhere.
    type_networks(lv, " \n, ")
    refute has_element?(lv, @warning)
  end

  test "appears when CLIENT_IP_HEADER is set but refused", %{conn: conn, admin: admin} do
    Application.put_env(:kiln_cms, :client_ip_header, {:refused, "fly-client-ip", "not Fly.io"})
    lv = open(conn, admin, [{"x-forwarded-for", "198.51.100.1"}])

    type_networks(lv, "198.51.100.0/24")
    assert has_element?(lv, @warning)
  end

  # Each patch sets the unfocused fields to what was rendered, so the rendered
  # form must hold what was typed, or showing the warning would reset it.
  test "every field keeps what was typed, on a change and after a refused mint", %{
    conn: conn,
    admin: admin
  } do
    viewer = seed(:viewer)
    lv = open(conn, admin, [{"x-forwarded-for", "198.51.100.1"}])

    typed = %{
      name: "svc",
      user_id: viewer.id,
      days: "90",
      access: "draft_write",
      rotate_days: "90",
      allowed_cidrs: "198.51.100.0/24\n0.0.0.0/0"
    }

    for render <- [&render_change/1, &render_submit/1] do
      lv |> form("#new-api-key-form", typed) |> render.()

      assert has_element?(lv, ~s|#new-api-key-form input[name=name][value=svc]|)
      assert has_element?(lv, ~s|#new-api-key-owner option[value="#{viewer.id}"][selected]|)
      refute has_element?(lv, ~s|#new-api-key-owner option[value="#{admin.id}"][selected]|)

      assert has_element?(
               lv,
               ~s|#new-api-key-form select[name=days] option[value="90"][selected]|
             )

      assert has_element?(lv, ~s|#new-api-key-form option[value=draft_write][selected]|)
      assert has_element?(lv, ~s|#new-api-key-rotation option[value="90"][selected]|)
      assert has_element?(lv, "#new-api-key-networks", "198.51.100.0/24")
      assert has_element?(lv, @warning)
    end

    refute has_element?(lv, "#new-key-banner")

    # Live writes shows only for Read + write, and keeps its tick there.
    lv |> form("#new-api-key-form", %{access: "read_write"}) |> render_change()
    lv |> form("#new-api-key-form", %{live_writes: "true"}) |> render_change()
    assert has_element?(lv, "#new-api-key-live-writes[checked]")
    assert has_element?(lv, "#new-api-key-networks", "198.51.100.0/24")
  end

  test "never blocks the mint, which empties the form and the warning with it", %{
    conn: conn,
    admin: admin
  } do
    lv = open(conn, admin, [{"x-real-ip", "198.51.100.1"}])

    lv
    |> form("#new-api-key-form", %{
      name: "behind-proxy",
      user_id: admin.id,
      days: "30",
      allowed_cidrs: "198.51.100.0/24"
    })
    |> render_submit()

    assert [%{allowed_cidrs: ["198.51.100.0/24"]}] =
             Enum.filter(Accounts.list_all_api_keys!(actor: admin), &(&1.name == "behind-proxy"))

    assert has_element?(lv, "#new-key-banner")
    refute has_element?(lv, @warning)
    refute has_element?(lv, "#new-api-key-networks", "198.51.100.0/24")
    refute has_element?(lv, "#new-api-key-form input[name=name][value]")
    assert has_element?(lv, ~s|#new-api-key-owner option[value="#{admin.id}"][selected]|)
  end

  test "is absent with no forwarding header", %{conn: conn, admin: admin} do
    lv = open(conn, admin, [])
    type_networks(lv, "198.51.100.0/24")
    refute has_element?(lv, @warning)
  end

  test "appears when TRUSTED_PROXIES does not list the peer, or does not parse", %{
    conn: conn,
    admin: admin
  } do
    for proxies <- [["192.0.2.0/24"], ["10.0.0.0/33"]] do
      Application.put_env(:kiln_cms, :trusted_proxies, proxies)
      lv = open(conn, admin, [{"x-forwarded-for", "198.51.100.1"}])
      type_networks(lv, "198.51.100.0/24")
      assert has_element?(lv, @warning), "no warning with #{inspect(proxies)}"
    end
  end

  test "is absent once a trusted proxy or a platform header is configured", %{
    conn: conn,
    admin: admin
  } do
    for {key, value} <- [
          # The peer has to be on the list (ADR 0123); ConnCase's are in 10/8.
          trusted_proxies: ["10.0.0.0/8"],
          client_ip_header: {:header, "fly-client-ip"}
        ] do
      Application.put_env(:kiln_cms, key, value)
      lv = open(conn, admin, [{"x-forwarded-for", "198.51.100.1"}])
      type_networks(lv, "198.51.100.0/24")
      refute has_element?(lv, @warning), "still warned with #{key} set"
      Application.delete_env(:kiln_cms, key)
    end
  end
end
