defmodule KilnCMSWeb.OverviewProvenanceWarningTest do
  @moduledoc """
  The overview's "served unsigned" strip (#1929): provenance is on but no
  signing key resolves. Its own file and `async: false`, because it flips the
  VM-global provenance config.
  """
  use KilnCMSWeb.ConnCase, async: false
  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Provenance

  @password "password123456"

  setup do
    prev = Application.get_env(:kiln_cms, Provenance)

    Application.put_env(:kiln_cms, Provenance,
      enabled: true,
      signing_key: {:env, %{"var" => "KILN_TEST_UNSET_#{System.unique_integer([:positive])}"}}
    )

    Provenance.forget_stored_key()

    on_exit(fn ->
      Application.put_env(:kiln_cms, Provenance, prev)
      Provenance.forget_stored_key()
    end)

    :ok
  end

  defp log_in(conn, role) do
    email = "ov-prov-#{System.unique_integer([:positive])}@example.com"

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

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  test "a platform admin is told content is unsigned, and can generate a key", %{conn: conn} do
    {:ok, view, html} = conn |> log_in(:admin) |> live(~p"/editor/overview")

    assert html =~ "served unsigned"
    assert html =~ "KILN_PROVENANCE_KEY_FILE"

    html = view |> element("#overview-provenance-generate") |> render_click()

    assert html =~ "Signing key generated"
    refute has_element?(view, "#overview-provenance-warning")
    assert Provenance.key_available?()
  end

  test "an editor sees nothing: the key is not theirs to set", %{conn: conn} do
    {:ok, _view, html} = conn |> log_in(:editor) |> live(~p"/editor/overview")
    refute html =~ "served unsigned"
  end

  test "absent when provenance is switched off", %{conn: conn} do
    cfg = Application.get_env(:kiln_cms, Provenance)
    Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :enabled, false))

    {:ok, _view, html} = conn |> log_in(:admin) |> live(~p"/editor/overview")
    refute html =~ "served unsigned"
  end

  describe "a revoked signing key" do
    # Mount a key, then revoke it. Returns its id.
    defp mount_revoked_key! do
      var = "KILN_TEST_OV_REVOKED_#{System.unique_integer([:positive])}"
      System.put_env(var, KilnCMS.Keys.generate_rsa_pem())
      on_exit(fn -> System.delete_env(var) end)
      cfg = Application.get_env(:kiln_cms, Provenance)

      Application.put_env(
        :kiln_cms,
        Provenance,
        Keyword.put(cfg, :signing_key, {:env, %{"var" => var}})
      )

      {:ok, %{key_id: key_id}} = KilnCMS.Provenance.KeyRegistry.current()
      cfg = Application.get_env(:kiln_cms, Provenance)
      Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :revoked_key_ids, [key_id]))
      key_id
    end

    test "is its own strip, naming the key, with no Generate button", %{conn: conn} do
      key_id = mount_revoked_key!()

      {:ok, view, _html} = conn |> log_in(:admin) |> live(~p"/editor/overview")

      assert has_element?(view, "#overview-provenance-revoked", key_id)
      assert has_element?(view, "#overview-provenance-revoked", "KILN_PROVENANCE_KEY_FILE")
      refute has_element?(view, "#overview-provenance-warning")
      refute has_element?(view, "#overview-provenance-generate")

      # Platform admins only, like the unsigned strip: an editor sees nothing.
      {:ok, editor_view, _html} = build_conn() |> log_in(:editor) |> live(~p"/editor/overview")
      refute has_element?(editor_view, "#overview-provenance-revoked")
    end

    test "a revoked generated key, with nothing mounted, gets the revoked strip", %{conn: conn} do
      conn = log_in(conn, :admin)
      {:ok, view, _html} = live(conn, ~p"/editor/overview")
      view |> element("#overview-provenance-generate") |> render_click()
      {:ok, %{key_id: key_id}} = KilnCMS.Provenance.KeyRegistry.current()

      cfg = Application.get_env(:kiln_cms, Provenance)
      Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :revoked_key_ids, [key_id]))

      {:ok, view, _html} = live(conn, ~p"/editor/overview")
      assert has_element?(view, "#overview-provenance-revoked", key_id)
      refute has_element?(view, "#overview-provenance-generate")
    end

    test "a generate event that arrives anyway is declined and writes nothing", %{conn: conn} do
      mount_revoked_key!()
      {:ok, view, _html} = conn |> log_in(:admin) |> live(~p"/editor/overview")

      html = render_hook(view, "generate_provenance_key", %{})

      assert html =~ "The signing key is revoked"
      refute html =~ "Signing key generated"
      assert {:error, _none} = Provenance.stored_key()
      assert has_element?(view, "#overview-provenance-revoked")
    end
  end
end
