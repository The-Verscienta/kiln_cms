defmodule KilnCMSWeb.ContentSigningLiveTest do
  @moduledoc """
  The Content signing page (`/editor/content-signing`, #3829): what it says of
  each state the keys can be in, rotating and forgetting from it, who is refused,
  and that nothing private is in it. What the two actions do to the rows is in
  `KilnCMS.Provenance.RotateSigningKeyTest`.
  """
  # async: false: the provenance config and SECRET_KEY_BASE are VM-global.
  use KilnCMSWeb.ConnCase, async: false
  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]
  import KilnCMS.Test.ProvenanceKeys
  import KilnCMS.Test.Upgrades, only: [user: 1, org_admin: 0, events: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.ConsoleOriginHelpers
  alias KilnCMS.Keys.Signing
  alias KilnCMS.Provenance
  alias KilnCMS.Provenance.MlDsaKey
  alias KilnCMS.Provenance.SigningKey
  alias KilnCMS.Repo
  alias KilnCMS.Test.SecretKeyBaseRotation
  alias KilnCMSWeb.ConsoleNav
  alias KilnCMSWeb.ContentSigningLive

  @path "/editor/content-signing"
  @rotate "#content-signing-rotate"
  @old "#content-signing-old-content"
  @new "#content-signing-new-content"
  @problem "#content-signing-ml-dsa-problem"
  @refused "#content-signing-rotate-refused"

  setup do
    configure!()
    ml_dsa_supported!(true)
    :ok
  end

  defp log_in(conn, user) do
    {:ok, signed_in} =
      AshAuthentication.Strategy.action(
        AshAuthentication.Info.strategy!(User, :password),
        :sign_in,
        %{"email" => to_string(user.email), "password" => "password123456"},
        []
      )

    conn
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(signed_in)
  end

  defp open(conn, user \\ user(:admin)) do
    {:ok, view, _html} = conn |> log_in(user) |> live(@path)
    view
  end

  defp ml_dsa_key do
    {:ok, key} = Signing.generate(:mldsa65)
    key
  end

  defp rows, do: Repo.all(from k in SigningKey, order_by: k.id)

  # A retired key whose sealed public half no configured secret opens.
  defp store_unopened!,
    do: store!(public_only(), %{status: :retired, sealed_public_key: "whatever"})

  defp html(view, selector),
    do: view |> element(selector) |> render() |> LazyHTML.from_fragment()

  defp confirmation(view, selector) do
    [confirm] = view |> html(selector) |> LazyHTML.attribute("data-confirm")
    confirm
  end

  # What is shown, and what the button beside it copies.
  defp public_key(view, selector) do
    [copied] =
      view
      |> html("#{selector}-copy[phx-hook=Clipboard]")
      |> LazyHTML.attribute("data-clipboard-text")

    {view |> html(selector) |> LazyHTML.text() |> String.trim(), String.trim(copied)}
  end

  describe "the RSA key" do
    test "is named, with no button, and says how it is replaced", %{conn: conn} do
      {:ok, %{key_id: id}} = Provenance.KeyRegistry.current()
      view = open(conn)
      assert has_element?(view, "#content-signing-rsa-id", id)
      assert has_element?(view, "#content-signing-rsa", "KILN_PROVENANCE_KEY_FILE replaces it")
      refute has_element?(view, "#content-signing-rsa button")
      refute has_element?(view, "#content-signing-rsa-problem")
    end

    test "says when it is revoked, missing or can't be decrypted", %{conn: conn} do
      conn = log_in(conn, user(:admin))
      store!(public_only())
      {:ok, %{key_id: id}} = Provenance.KeyRegistry.current()
      configure_keys!(revoked_key_ids: [id])
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#content-signing-rsa-id", id)
      assert has_element?(view, "#content-signing-rsa", "Revoked")
      assert has_element?(view, "#content-signing-rsa-problem", "Mount a new key")
      # And whatever the other key's state, nothing is signed without this one.
      assert has_element?(view, @new, "New content is not signed")

      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_CS"}}, revoked_key_ids: [])
      {:ok, view, _html} = live(conn, @path)
      refute has_element?(view, "#content-signing-rsa-id")
      assert has_element?(view, "#content-signing-rsa-problem", "from the Home page")

      {:ok, :generated} = Provenance.ensure_key(user(:admin))
      unseal_rsa_key!()
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#content-signing-rsa-problem", "outside the database")

      SecretKeyBaseRotation.rotate_to(SecretKeyBaseRotation.new_secret(), previous: [])
      Provenance.forget_stored_key()
      {:ok, view, _html} = live(log_in(build_conn(), user(:admin)), @path)
      assert has_element?(view, "#content-signing-rsa-problem", "PREVIOUS_SECRET_KEY_BASE")
    end
  end

  describe "the ML-DSA-65 key" do
    @tag :ml_dsa
    test "signing: its id, source and public half, and Rotate", %{conn: conn} do
      %{id: row_id, key_id: id, public_key_pem: pem} = store_pair!(ml_dsa_key())
      view = open(conn)
      assert has_element?(view, "#content-signing-ml-dsa-id", id)
      assert has_element?(view, "#content-signing-ml-dsa", "Signs new content")
      assert has_element?(view, "#content-signing-ml-dsa-source", "Generated by Kiln")
      assert has_element?(view, @new, "second signature")
      assert has_element?(view, @old, "can be verified")
      pem = String.trim(pem)
      assert public_key(view, "#content-signing-public-pem") == {pem, pem}
      refute has_element?(view, @problem)
      refute has_element?(view, @refused)
      assert has_element?(view, "#{@rotate}[phx-value-id='#{row_id}']")

      confirm = confirmation(view, @rotate)
      assert confirm =~ "can't be undone"
      assert confirm =~ "keeps verifying"
      assert confirm =~ "does not revoke"
      assert confirm =~ "five minutes"
    end

    test "missing: says when Kiln makes one, and offers no Rotate", %{conn: conn} do
      view = open(conn)
      assert has_element?(view, "#content-signing-ml-dsa-source", "No key yet")
      assert has_element?(view, @problem, "ten minutes after it starts")
      assert has_element?(view, @new, "RSA key only")
      refute has_element?(view, @old)
      refute has_element?(view, "#content-signing-rotation")
      assert has_element?(view, "#content-signing-retired-empty")

      require_both!(true)
      assert has_element?(open(conn), @new, "two signatures are required")
    end

    test "with an unusable private half: old content is good, and Rotate", %{conn: conn} do
      store!(public_only())
      view = open(conn)
      assert has_element?(view, @problem, "then rotate the key")
      assert has_element?(view, "#content-signing-ml-dsa", "Not signing")
      assert has_element?(view, @old, "can be verified")
      assert confirmation(view, @rotate) =~ "keeps verifying"
    end

    test "that no secret opens: old content is not good, before or after", %{conn: conn} do
      store!(public_only(), %{sealed_public_key: "whatever"})
      view = open(conn)
      assert has_element?(view, @problem, "PREVIOUS_SECRET_KEY_BASE")
      assert has_element?(view, @problem, "rotate the key")
      assert has_element?(view, @old, "can't be verified")
      # Not offered to be saved: nothing vouches for it.
      refute has_element?(view, "#content-signing-public")
      confirm = confirmation(view, @rotate)
      refute confirm =~ "keeps verifying"
      assert confirm =~ "rotating doesn't change that"
    end

    test "that no secret opens, and is registered as retired: old content is good", %{conn: conn} do
      public = public_only()
      store!(public, %{sealed_public_key: "whatever"})
      configure_keys!(retired_keys: [Signing.public_to_pem(public)])
      view = open(conn)
      assert has_element?(view, @old, "What it signed can be verified")
      assert confirmation(view, @rotate) =~ "keeps verifying"
    end

    test "whose row was changed is never vouched for, nor its key shown", %{conn: conn} do
      # Under the id of a key that is trusted.
      trusted = public_only()
      configure_keys!(retired_keys: [Signing.public_to_pem(trusted)])
      planted = store!(public_only(), %{key_id: key_id(trusted)})
      view = open(conn)
      assert has_element?(view, @problem, "changed outside Kiln")
      assert has_element?(view, @old, "changed outside Kiln")
      refute render(view) =~ String.trim(planted.public_key_pem)
      refute confirmation(view, @rotate) =~ "keeps verifying"
    end

    test "revoked: can be rotated, and stays revoked", %{conn: conn} do
      %{key_id: id} = store!(public_only())
      configure_keys!(revoked_key_ids: [id])
      view = open(conn)
      # Its private half is no good either, which doesn't hide this.
      assert has_element?(view, "#content-signing-ml-dsa", "Revoked")
      assert has_element?(view, @old, "because the key is revoked")
      refute has_element?(view, "#content-signing-public")
      confirm = confirmation(view, @rotate)
      assert confirm =~ "stays revoked"
      refute confirm =~ "does not revoke"
    end

    test "mounted and unusable: no Rotate, and the unused stored key is named", %{conn: conn} do
      %{key_id: stored} = store!(public_only())
      mount_ml_dsa!("not a key")
      view = open(conn)
      assert has_element?(view, "#content-signing-ml-dsa-source", "Mounted")
      refute has_element?(view, "#content-signing-ml-dsa-id")
      assert has_element?(view, @problem, "Mount a new one")
      assert has_element?(view, @refused, "mounted key can't be rotated here")
      assert has_element?(view, "#content-signing-unused", stored)
      refute has_element?(view, @rotate)
      assert has_element?(view, "#content-signing-retired-empty")
    end

    @tag :ml_dsa
    test "mounted: signing, and then revoked, without a Rotate either way", %{conn: conn} do
      conn = log_in(conn, user(:admin))
      mounted = ml_dsa_key()
      mount_ml_dsa!(Signing.private_to_pem(mounted))
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#content-signing-ml-dsa-id", key_id(mounted))
      assert has_element?(view, @new, "second signature")
      assert has_element?(view, @refused, "mounted key can't be rotated here")
      refute has_element?(view, @rotate)

      configure_keys!(revoked_key_ids: [key_id(mounted)])
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#content-signing-ml-dsa", "Revoked")
      assert has_element?(view, @problem, "Mount a new one")
      refute has_element?(view, @rotate)
    end

    test "on a server without ML-DSA-65, or with signing off: says so", %{conn: conn} do
      conn = log_in(conn, user(:admin))
      store!(public_only())
      ml_dsa_supported!(false)
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @problem, "Erlang/OTP 29.2")
      assert has_element?(view, @old, "This server can't check")
      refute has_element?(view, @rotate)
      refute has_element?(view, "#content-signing-off")

      ml_dsa_supported!(true)
      configure_keys!(enabled: false)
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, "#content-signing-off", "KILN_PROVENANCE_ENABLED")
      assert has_element?(view, @refused, "Content signing is off")
      refute has_element?(view, @new)
      refute has_element?(view, @problem)
      refute has_element?(view, @rotate)
    end

    test "when the keys can't be read: says so, and doesn't call it missing", %{conn: conn} do
      conn = log_in(conn, user(:admin))
      lose_signing_keys_table!()
      {:ok, view, _html} = live(conn, @path)
      assert has_element?(view, @problem, "could not be read")
      assert has_element?(view, "#content-signing-retired-unavailable")
      refute has_element?(view, "#content-signing-retired-empty")
      refute has_element?(view, @rotate)
    end
  end

  describe "the retired keys" do
    test "that only the configuration lists are shown apart from the stored ones", %{conn: conn} do
      stored = public_only()
      listed = public_only()
      store!(stored, %{status: :retired})

      configure_keys!(
        retired_keys: [Signing.public_to_pem(stored), Signing.public_to_pem(listed)]
      )

      view = open(conn)

      assert has_element?(view, "#content-signing-registered", key_id(listed))
      refute has_element?(view, "#content-signing-registered", key_id(stored))
      assert has_element?(view, "#content-signing-retired-keys", key_id(stored))
    end

    test "each with its date, whether it verifies, and Forget only where it can be", %{conn: conn} do
      at = ~U[2026-11-02 08:30:00.000000Z]
      good = store!(public_only(), %{status: :retired, retired_at: at})
      revoked = store!(public_only(), %{status: :retired})
      swapped = store!(public_only(), %{status: :retired, key_id: key_id(public_only())})
      gone = store_unopened!()
      configure_keys!(revoked_key_ids: [revoked.key_id])
      view = open(conn)

      for {row, revoked, verifies} <- [
            {good, "No", "Yes"},
            {revoked, "Yes", "No: it is revoked"},
            {swapped, "No", "No: its row was changed outside Kiln"},
            {gone, "No", "No: no configured SECRET_KEY_BASE opens it"}
          ] do
        tr = "#content-signing-key-#{row.id}"
        assert has_element?(view, "#{tr} td:nth-child(1)", row.key_id)
        assert has_element?(view, "#{tr} td:nth-child(3)", revoked)
        assert has_element?(view, "#{tr} td:nth-child(4)", verifies)

        assert has_element?(view, "#content-signing-forget-#{row.id}") == (row.id == gone.id)
      end

      assert has_element?(view, "#content-signing-key-#{good.id}", "2026-11-02 08:30 UTC")

      confirm = confirmation(view, "#content-signing-forget-#{gone.id}")
      assert confirm =~ gone.key_id
      assert confirm =~ "final"
      assert confirm =~ "old SECRET_KEY_BASE could still bring the key back"
    end

    test "Forget says what it costs for a key that is registered, or revoked", %{conn: conn} do
      public = public_only()
      registered = store!(public, %{status: :retired, sealed_public_key: "whatever"})
      revoked = store_unopened!()

      configure_keys!(
        retired_keys: [Signing.public_to_pem(public)],
        revoked_key_ids: [revoked.key_id]
      )

      view = open(conn)

      for {row, expected} <- [
            {registered, "Keep it listed there."},
            {revoked, "The key is revoked"}
          ] do
        confirm = confirmation(view, "#content-signing-forget-#{row.id}")
        assert confirm =~ "This is final."
        assert confirm =~ expected
        refute confirm =~ "Afterwards nothing can"
      end
    end

    test "without a usable RSA key: only their own signatures are promised", %{conn: conn} do
      row = store!(public_only(), %{status: :retired})
      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_CS"}})

      assert has_element?(
               open(conn),
               "#content-signing-key-#{row.id} td:nth-child(4)",
               "Only its own signatures"
             )
    end

    test "Forget deletes the row and records who did", %{conn: conn} do
      gone = store_unopened!()
      admin = user(:admin)
      view = open(conn, admin)

      html = view |> element("#content-signing-forget-#{gone.id}") |> render_click()
      assert html =~ "Retired key deleted."
      assert has_element?(view, "#content-signing-retired-empty")
      assert rows() == []

      assert [event] = events(:provenance_key_forgotten)
      assert event.actor_id == admin.id
      assert event.metadata == %{"key_id" => gone.key_id}
      assert is_binary(event.ip)

      # A page that still showed it, and an id that never was one.
      for id <- [gone.id, "nonsense"],
          do: assert(render_hook(view, "forget", %{"id" => id}) =~ "no longer there")
    end

    test "a forged Forget of a key that may not be is refused", %{conn: conn} do
      active = store!(public_only())
      good = store!(public_only(), %{status: :retired})
      swapped = store!(public_only(), %{status: :retired, key_id: key_id(public_only())})
      before = rows()
      view = open(conn)

      for {row, message} <- [
            {active, "This key is in use"},
            {good, "This key still opens"},
            {swapped, "changed outside Kiln, so it was kept"}
          ],
          do: assert(render_hook(view, "forget", %{"id" => row.id}) =~ message)

      assert rows() == before
      assert events(:provenance_key_forgotten) == []
    end
  end

  describe "rotating" do
    @describetag :ml_dsa

    test "shows the new key to save, and the old one as retired", %{conn: conn} do
      old = store_pair!(ml_dsa_key())
      admin = user(:admin)
      view = open(conn, admin)

      html = view |> element(@rotate) |> render_click()
      assert html =~ "Key rotated. New content is signed with the new key."

      %{key_id: new_id} = MlDsaKey.state()
      refute new_id == old.key_id
      new = Repo.get_by!(SigningKey, key_id: new_id)

      assert has_element?(view, "#content-signing-new-key-id", new_id)
      assert has_element?(view, "#content-signing-new-key", "outside the database")
      assert {pem, pem} = public_key(view, "#content-signing-new-key-pem")
      assert pem == String.trim(new.public_key_pem)
      # Once is enough.
      refute has_element?(view, "#content-signing-public")

      assert has_element?(view, "#content-signing-ml-dsa-id", new_id)
      assert has_element?(view, "#{@rotate}[phx-value-id='#{new.id}']")
      assert has_element?(view, "#content-signing-key-#{old.id} td:nth-child(4)", "Yes")

      assert [%{actor_id: actor_id, ip: ip}] = events(:provenance_key_rotated)
      assert actor_id == admin.id
      assert is_binary(ip)

      assert render_hook(view, "copied", %{}) =~ "Copied to clipboard."
    end

    test "without a usable RSA key promises no signing and no content", %{conn: conn} do
      store_pair!(ml_dsa_key())
      configure_keys!(signing_key: {:env, %{"var" => "KILN_TEST_UNSET_CS"}})
      view = open(conn)
      assert has_element?(view, @old, "signatures it made can still be checked")
      refute has_element?(view, @old, "What it signed can be verified")
      confirm = confirmation(view, @rotate)
      assert confirm =~ "signatures the old key made can still be checked"
      refute confirm =~ "keeps verifying"

      html = view |> element(@rotate) |> render_click()
      assert html =~ "Key rotated."
      refute html =~ "New content is signed with the new key"
    end

    test "replaces a key whose id was altered", %{conn: conn} do
      old = store_pair!(ml_dsa_key())
      Repo.update_all(from(k in SigningKey, where: k.id == ^old.id), set: [key_id: "  "])
      view = open(conn)
      assert view |> element(@rotate) |> render_click() =~ "Key rotated."
      assert Repo.get!(SigningKey, old.id).status == :retired
      assert MlDsaKey.status() == :available
    end

    test "from a stale page is refused, and the page catches up", %{conn: conn} do
      old = store_pair!(ml_dsa_key())
      view = open(conn)
      {:ok, new} = MlDsaKey.rotate(old.id, actor: user(:admin))
      before = rows()

      html = view |> element(@rotate) |> render_click()
      assert html =~ "no longer the one in use"
      refute has_element?(view, "#content-signing-new-key")
      assert has_element?(view, "#content-signing-ml-dsa-id", new.key_id)
      assert rows() == before
      assert [_only_the_first] = events(:provenance_key_rotated)
    end

    test "is refused when a key was mounted since the page opened", %{conn: conn} do
      store_pair!(ml_dsa_key())
      view = open(conn)
      before = rows()
      mount_ml_dsa!("not a key")

      assert view |> element(@rotate) |> render_click() =~ "mounted key can&#39;t be rotated here"
      refute has_element?(view, @rotate)
      assert rows() == before
    end
  end

  test "an event with a payload of another shape does nothing", %{conn: conn} do
    store!(public_only())
    store_unopened!()
    before = rows()
    view = open(conn)

    for event <- ~w(rotate forget),
        params <- [%{}, %{"id" => ["x"]}],
        do: assert(render_hook(view, event, params) =~ "content-signing-page")

    assert render_hook(view, "rotate", %{"id" => "nonsense"}) =~ "The key could not be rotated."

    assert rows() == before
  end

  @tag :ml_dsa
  test "holds nothing private, before a rotation or after it", %{conn: conn} do
    stored = store_pair!(ml_dsa_key())
    unopened = store_unopened!()
    view = open(conn)

    check = fn ->
      assigns = :sys.get_state(view.pid).socket.assigns
      # `inspect` elides sensitive attributes, so the terms themselves.
      held = :erlang.term_to_binary(Map.drop(assigns, [:current_user, :current_org, :actor]))
      html = render(view)

      for row <- rows(), secret <- [row.private_key_encrypted, row.sealed_public_key], secret do
        assert :binary.match(held, secret) == :nomatch
        refute html =~ Base.encode64(secret)
      end

      refute html =~ "PRIVATE KEY"
      assert :binary.match(held, "PRIVATE KEY") == :nomatch
    end

    check.()
    view |> element(@rotate) |> render_click()
    assert has_element?(view, "#content-signing-new-key")
    check.()
    refute render(view) =~ Base.encode64(stored.private_key_encrypted)
    assert has_element?(view, "#content-signing-key-#{unopened.id}")
  end

  describe "who may" do
    test "nobody else opens it, and the navigation doesn't offer it", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, @path)

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               conn |> log_in(user(:editor)) |> live(@path)

      site_admin = org_admin()

      assert {:error, {:live_redirect, %{to: "/access-denied?needs=platform"}}} =
               conn |> log_in(site_admin) |> live(@path)

      for user <- [user(:editor), site_admin] do
        refute :content_signing in found(user)
        {:ok, _view, html} = build_conn() |> log_in(user) |> live(~p"/editor/overview")
        refute html =~ @path
      end

      assert :content_signing in found(user(:admin))
      assert has_element?(open(conn), ~s(aside a[href="#{@path}"][aria-current="page"]))
    end

    defp found(user), do: "ml-dsa" |> ConsoleNav.search(user, nil) |> Enum.map(& &1.key)

    test "an event is refused for anyone but a platform admin" do
      active = store!(public_only())
      gone = store_unopened!()
      before = rows()

      lapsed = %{
        user(:editor)
        | granted_role: :admin,
          granted_role_expires_at: DateTime.add(DateTime.utc_now(), -60, :second)
      }

      held = &Map.drop(&1.assigns, [:flash, :__changed__])

      for user <- [user(:editor), org_admin(), lapsed],
          {event, params} <- [
            {"rotate", %{"id" => active.id}},
            {"forget", %{"id" => gone.id}}
          ] do
        socket = %Phoenix.LiveView.Socket{
          assigns: %{__changed__: %{}, flash: %{}, current_user: user, security_context: %{}}
        }

        assert {:noreply, refused} = ContentSigningLive.handle_event(event, params, socket)
        assert refused.assigns.flash["error"] =~ "Only platform administrators"
        # By the page itself: the action would refuse too, and the page reload.
        assert held.(refused) == held.(socket)
      end

      assert rows() == before
    end

    test "nor a platform admin while the console shares an origin with sites", %{conn: conn} do
      active = store!(public_only())
      gone = store_unopened!()
      before = rows()
      KilnCMS.OrgFixtures.org("content-signing-second")
      conn = log_in(conn, user(:admin))

      # A page opened before there was a second site has its buttons.
      ConsoleOriginHelpers.declare_console_host()
      {:ok, early, _html} = live(conn, @path)
      assert has_element?(early, @rotate)
      ConsoleOriginHelpers.forget_console_host()

      {:ok, late, _html} = live(conn, @path)
      assert has_element?(late, "#console-origin-notice")
      assert has_element?(late, "#content-signing-ml-dsa-id", active.key_id)

      for view <- [early, late] do
        for {event, params} <- [
              {"rotate", %{"id" => active.id}},
              {"forget", %{"id" => gone.id}}
            ],
            do: assert(render_hook(view, event, params) =~ "while the console shares its address")

        assert has_element?(view, "#console-origin-notice")
        refute has_element?(view, @rotate)
        refute has_element?(view, "#content-signing-forget-#{gone.id}")
      end

      assert rows() == before
      assert events(:provenance_key_rotated) == []
    end
  end
end
