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
  alias KilnCMS.Test.SecretKeyBaseRotation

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

  @tag :ml_dsa
  test "the button makes the ML-DSA-65 key too (#3829)", %{conn: conn} do
    {:ok, view, _html} = conn |> log_in(:admin) |> live(~p"/editor/overview")
    view |> element("#overview-provenance-generate") |> render_click()
    assert Provenance.MlDsaKey.status() == :available
  end

  # #3699: a generated key no SECRET_KEY_BASE opens. Generate would fail on
  # the singleton row, so the strip gives the recovery step instead.
  test "a stored key that can't be decrypted gets the recovery step, not Generate", %{conn: conn} do
    platform_admin =
      Ash.Seed.seed!(User, %{
        email: "ov-prov-gen-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt(@password),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    {:ok, :generated} = Provenance.ensure_key(platform_admin)
    SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
    Provenance.forget_stored_key()

    {:ok, view, html} = conn |> log_in(:admin) |> live(~p"/editor/overview")

    assert html =~ "can&#39;t be decrypted"

    assert has_element?(
             view,
             "#overview-provenance-undecryptable",
             "re-fire existing content"
           )

    assert has_element?(view, "#overview-provenance-undecryptable", "PREVIOUS_SECRET_KEY_BASE")
    refute has_element?(view, "#overview-provenance-generate")

    # A page rendered before the key went bad still has the button.
    html = render_click(view, "generate_provenance_key", %{})
    assert html =~ "can&#39;t be decrypted, so a new one can&#39;t be generated"
  end

  test "a stored key Kiln refuses gets its own advice, not Generate", %{conn: conn} do
    {:ok, :generated} = Provenance.ensure_key(KilnCMS.Test.Upgrades.user(:admin))
    KilnCMS.Test.ProvenanceKeys.unseal_rsa_key!()

    {:ok, view, html} = conn |> log_in(:admin) |> live(~p"/editor/overview")
    assert html =~ "the stored signing key is refused"
    refute html =~ "there is no provenance signing key"
    assert has_element?(view, "#overview-provenance-unverified", "outside the database")
    refute has_element?(view, "#overview-provenance-undecryptable")
    refute has_element?(view, "#overview-provenance-generate")

    html = render_click(view, "generate_provenance_key", %{})
    assert html =~ "already stored but refused"
  end

  test "a mail key Kiln can't confirm is said, with no generate button", %{conn: conn} do
    cfg = Application.get_env(:kiln_cms, Provenance)
    Application.put_env(:kiln_cms, Provenance, Keyword.put(cfg, :signing_key, :dkim))
    pem = KilnCMS.Keys.generate_rsa_pem()
    {:ok, public_key} = KilnCMS.Keys.rsa_public_key_b64(pem)
    KilnCMS.Mail.ensure_settings!()

    KilnCMS.Repo.update_all("mail_settings",
      set: [
        dkim_private_key_encrypted: KilnCMS.Keys.Vault.encrypt(pem),
        dkim_public_key: public_key
      ]
    )

    conn = log_in(conn, :admin)
    {:ok, view, html} = live(conn, ~p"/editor/overview")
    assert html =~ "the mail signing key is refused"
    refute html =~ "there is no provenance signing key"
    assert has_element?(view, "#overview-provenance-mail-key", "Mail page")
    refute has_element?(view, "#overview-provenance-generate")
    assert render_click(view, "generate_provenance_key", %{}) =~ "The Mail page says"

    {:ok, _view, html} = live(conn, ~p"/editor/content-signing")
    assert html =~ "The Mail page says"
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

  describe "both signatures required (#3829)" do
    import KilnCMS.Test.ProvenanceKeys

    @strip "#overview-provenance-both-signatures"

    setup do
      configure!()
      ml_dsa_supported!(true)
      require_both!(true)
      :ok
    end

    test "with no ML-DSA-65 key is its own strip, with what to do about it", %{conn: conn} do
      conn = log_in(conn, :admin)

      for {cause, advice} <- [
            {fn -> :ok end, "ten minutes after it starts"},
            {fn -> store!(public_only()) end, "then rotate the key"},
            {fn ->
               KilnCMS.Repo.delete_all(KilnCMS.Provenance.SigningKey)
               store!(public_only(), %{sealed_public_key: "whatever"})
             end, "If it is lost, rotate the key"},
            {fn -> ml_dsa_supported!(false) end, "Erlang/OTP 29.2"},
            {fn ->
               ml_dsa_supported!(true)
               lose_signing_keys_table!()
             end, "could not be read"}
          ] do
        cause.()
        {:ok, view, _html} = live(conn, ~p"/editor/overview")
        assert has_element?(view, @strip, advice)
        assert has_element?(view, @strip, "KILN_PROVENANCE_REQUIRE_BOTH_SIGNATURES")
        assert has_element?(view, "#{@strip} a[href='/editor/content-signing']")
        refute has_element?(view, "#overview-provenance-warning")
      end
    end

    @tag :ml_dsa
    test "offers rotation for a revoked stored key, and not for a mounted one", %{conn: conn} do
      conn = log_in(conn, :admin)
      {:ok, key} = KilnCMS.Keys.Signing.generate(:mldsa65)
      %{key_id: id} = store_pair!(key)
      configure_keys!(revoked_key_ids: [id])
      {:ok, view, _html} = live(conn, ~p"/editor/overview")
      assert has_element?(view, @strip, "Rotate it")

      # The same revoked key, mounted, and then a file that isn't one.
      for pem <- [KilnCMS.Keys.Signing.private_to_pem(key), "not a key"] do
        mount_ml_dsa!(pem)
        {:ok, view, _html} = live(conn, ~p"/editor/overview")
        assert has_element?(view, @strip, "Mount a new one")
        refute has_element?(view, @strip, "otate")
      end
    end

    test "is not shown to an editor, with the setting off, or beside no RSA key", %{conn: conn} do
      {:ok, view, _html} = build_conn() |> log_in(:editor) |> live(~p"/editor/overview")
      refute has_element?(view, @strip)

      conn = log_in(conn, :admin)
      require_both!(false)
      {:ok, view, _html} = live(conn, ~p"/editor/overview")
      refute has_element?(view, @strip)

      require_both!(true)
      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_OV"}})
      {:ok, view, _html} = live(conn, ~p"/editor/overview")
      refute has_element?(view, @strip)
      assert has_element?(view, "#overview-provenance-warning")
    end

    @tag :ml_dsa
    test "is gone once there is a key", %{conn: conn} do
      {:ok, key} = KilnCMS.Keys.Signing.generate(:mldsa65)
      store_pair!(key)
      {:ok, view, _html} = conn |> log_in(:admin) |> live(~p"/editor/overview")
      refute has_element?(view, @strip)
    end
  end
end
