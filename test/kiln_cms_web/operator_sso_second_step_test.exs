defmodule KilnCMSWeb.OperatorSsoSecondStepTest do
  @moduledoc """
  The operator provider's second step standing in for Kiln's (ADR 0125,
  `OIDC_MFA_MAX_AGE`), over HTTP through the real `:sso` strategy and Assent
  against `KilnCMS.SiteSsoFixtures`'s stub provider, so `amr` and `auth_time`
  come from an ID token Assent has verified.

  What must hold: off, nothing changes; on, only `mfa` in `amr` with a recent
  `auth_time` turns the prompt into a finished sign-in, and nothing else does.
  Every refusal stays. The step counts where the question is "did this
  sign-in pass a second step" and never for the actions that want Kiln's own
  in the last 15 minutes. Such a session proves its email before it adds a
  first factor. A site's own provider never gets any of it.

  `async: false`: the strategy's HTTP adapter and `:sso_oidc` are global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.PasskeyFixtures, only: [passkey_user: 1, enroll: 2]
  import KilnCMS.SecondFactorFixtures, only: [member!: 3, policy_row!: 2, seed_user: 1]
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.EnrolmentProof
  alias KilnCMS.Accounts.RestoreHold
  alias KilnCMS.Repo
  alias KilnCMS.SiteSsoFixtures, as: F
  alias KilnCMS.TwoFactorFixtures
  alias KilnCMSWeb.AuthController
  alias KilnCMSWeb.SecondFactorGate
  alias KilnCMSWeb.SecurityLog
  alias KilnCMSWeb.SignInMarker

  @moduletag :capture_log

  @age 43_200
  @page "/editor/tasks?focus=mine"

  setup_all do
    %{key: F.signing_key()}
  end

  setup do
    put_env(:ash_authentication, :http_adapter, {
      Assent.HTTPAdapter.Req,
      plug: {Req.Test, KilnCMS.Accounts.SiteSso}
    })

    :ok
  end

  # --- helpers -------------------------------------------------------------------

  defp put_env(app, key, value) do
    previous = Application.fetch_env(app, key)
    Application.put_env(app, key, value)

    on_exit(fn ->
      case previous do
        {:ok, was} -> Application.put_env(app, key, was)
        :error -> Application.delete_env(app, key)
      end
    end)
  end

  defp accept_mfa(age) do
    config = Application.fetch_env!(:kiln_cms, :sso_oidc)

    put_env(
      :kiln_cms,
      :sso_oidc,
      if(age,
        do: Keyword.put(config, :mfa_max_age, age),
        else: Keyword.delete(config, :mfa_max_age)
      )
    )
  end

  defp now, do: :os.system_time(:second)

  defp mfa(ago \\ 60), do: %{"amr" => ["pwd", "mfa"], "auth_time" => now() - ago}

  defp app_holder(role \\ :editor) do
    {user, _secret} = TwoFactorFixtures.enabled_user(role: role)
    user
  end

  # The whole flow for `user`'s address, the ID token carrying `claims`.
  defp sso(conn, user, claims, key) do
    F.stub_provider!(key, %{})
    conn = get(conn, "/auth/user/sso")
    query = conn |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    F.stub_provider!(
      key,
      Map.merge(
        %{
          "aud" => "kiln-test-client",
          "email" => to_string(user.email),
          "nonce" => query["nonce"]
        },
        claims
      )
    )

    get(conn, "/auth/user/sso/callback", %{"code" => "c0de", "state" => query["state"]})
  end

  defp prompted?(conn) do
    redirected_to(conn) == "/sign-in/verify" and get_session(conn, "user_token") == nil and
      is_binary(get_session(conn, :pending_2fa))
  end

  defp sign_ins(user) do
    Repo.all(
      from(e in "security_events",
        where: e.type == "sign_in" and e.actor_id == type(^user.id, :binary_id),
        select: e.metadata
      )
    )
  end

  # `AuthController.success/4` as a strategy's callback reaches it, on `host`
  # with `site` resolved, for a user whose record carries what
  # `RegisterWithSso` stamps.
  defp succeed(activity, user, site, host \\ nil) do
    {user, token} = TwoFactorFixtures.with_first_factor_token(user)
    user = Ash.Resource.put_metadata(user, :sso_second_factor_at, DateTime.utc_now())

    build_conn()
    |> org_conn(site)
    |> then(&if(host, do: %{&1 | host: host}, else: &1))
    |> assign(:current_org, site)
    |> Plug.Conn.put_private(:phoenix_endpoint, KilnCMSWeb.Endpoint)
    |> Plug.Test.init_test_session(%{})
    |> Phoenix.Controller.fetch_flash([])
    |> AuthController.success(activity, user, token)
  end

  defp canonical_host, do: URI.parse(KilnCMSWeb.Endpoint.url()).host

  defp passkey_editor(site) do
    user = passkey_user(:viewer)
    {:ok, _} = enroll(user, "k2-pk-#{user.id}")
    member!(user, site, :editor)
  end

  # --- off -----------------------------------------------------------------------

  describe "off (OIDC_MFA_MAX_AGE unset)" do
    test "a token that says mfa still stops at Kiln's prompt", %{conn: conn, key: key} do
      accept_mfa(nil)
      user = app_holder()
      conn = sso(conn, user, mfa(), key)

      assert prompted?(conn)
      assert get_session(conn, :sign_in_method) == "sso"
    end

    test "a sign-in with no second factor owed is marked as before, plus its provider",
         %{conn: conn, key: key} do
      accept_mfa(nil)
      user = seed_user(%{role: :editor})
      conn = sso(conn, user, mfa(), key)

      assert redirected_to(conn) == "/editor/overview"

      assert %{
               method: "sso",
               provider: "operator",
               second_factor_at: nil,
               sso_second_factor_at: nil
             } =
               SignInMarker.read(conn)

      assert [%{"method" => "sso"} = metadata] = sign_ins(user)
      refute Map.has_key?(metadata, "second_factor")
    end
  end

  # --- on ------------------------------------------------------------------------

  describe "on" do
    setup do
      accept_mfa(@age)
      :ok
    end

    test "mfa and a recent auth_time: signed in, without Kiln's prompt", %{conn: conn, key: key} do
      user = app_holder()
      conn = sso(conn, user, mfa(), key)

      assert redirected_to(conn) == "/editor/overview"
      assert is_binary(get_session(conn, "user_token"))
      assert get_session(conn, :pending_2fa) == nil
      assert get_session(conn, :sign_in_method) == nil

      marker = SignInMarker.read(conn)
      assert %{method: "sso", provider: "operator", second_factor_at: nil} = marker
      assert_in_delta DateTime.to_unix(marker.sso_second_factor_at), now() - 60, 5
    end

    test "the security log says the second step came from the provider", %{conn: conn, key: key} do
      user = app_holder()
      sso(conn, user, mfa(), key)

      assert [%{"method" => "sso", "second_factor" => "sso"}] = sign_ins(user)

      assert SecurityLog.second_factor_label("sso") ==
               "Second step at the single sign-on provider"
    end

    test "anything short of that still prompts", %{key: key} do
      cases = %{
        "no amr" => %{"auth_time" => now() - 60},
        "amr without mfa" => %{"amr" => ["pwd"], "auth_time" => now() - 60},
        "amr not a list" => %{"amr" => "mfa", "auth_time" => now() - 60},
        "no auth_time" => %{"amr" => ["mfa"]},
        "auth_time not a number" => %{"amr" => ["mfa"], "auth_time" => "#{now()}"},
        "auth_time too old" => mfa(@age + 120),
        "auth_time in the future" => mfa(-600)
      }

      for {name, claims} <- cases do
        user = app_holder()
        assert prompted?(sso(build_conn(), user, claims, key)), name
        assert sign_ins(user) == [], name
      end
    end

    test "a sign-in Kiln would not prompt is unchanged, and records no provider step",
         %{conn: conn, key: key} do
      user = seed_user(%{role: :editor})
      conn = sso(conn, user, mfa(), key)

      assert redirected_to(conn) == "/editor/overview"
      assert %{provider: "operator", sso_second_factor_at: nil} = SignInMarker.read(conn)
      refute Map.has_key?(hd(sign_ins(user)), "second_factor")
    end

    test "goes back to the console page asked for, query and all", %{conn: conn, key: key} do
      user = app_holder()
      conn = get(conn, @page)
      assert redirected_to(conn) == "/sign-in"

      conn = sso(conn, user, mfa(), key)
      assert redirected_to(conn) == @page
      assert get_session(conn, :return_to) == nil
    end

    test "an off-site return address is refused", %{key: key} do
      for address <- ["//evil.example/editor", "https://evil.example/editor", "/\\evil.example"] do
        user = app_holder()
        conn = build_conn() |> init_test_session(%{return_to: address}) |> sso(user, mfa(), key)
        assert redirected_to(conn) == "/editor/overview", address
      end
    end

    test "an account held after a restore is still refused", %{conn: conn, key: key} do
      user = app_holder()
      Ash.Seed.update!(user, %{hashed_password: RestoreHold.sentinel(~U[2026-12-01 09:30:15Z])})

      conn = sso(conn, user, mfa(), key)

      assert redirected_to(conn) == "/sign-in"
      assert get_session(conn, "user_token") == nil
      assert get_session(conn, :pending_2fa) == nil
      assert sign_ins(user) == []
    end
  end

  # --- what the provider's step counts for ---------------------------------------

  describe "the 15-minute actions" do
    test "still ask for Kiln's own code, a minute after the provider's", %{conn: conn, key: key} do
      accept_mfa(@age)
      admin = app_holder(:admin)

      signed_in = sso(conn, admin, mfa(60), key)
      assert is_binary(get_session(signed_in, "user_token"))
      assert %{second_factor_at: nil} = SignInMarker.read(signed_in)

      {:ok, view, html} = signed_in |> recycle() |> live("/editor/two-factor")
      assert html =~ ~s(id="two-factor-policy-code")

      html =
        view
        |> form("#two-factor-policy-form", policy: %{required_for: "admins", grace_days: "7"})
        |> render_submit()

      assert html =~ "Confirm with a code from your authenticator app"
    end
  end

  describe "a passkey-only account past its site's deadline" do
    setup do
      accept_mfa(@age)
      site = org("k2-pko")
      policy_row!(site, :editors)
      %{site: site, user: passkey_editor(site)}
    end

    test "is not sent through the passkey step-up after the provider's step",
         %{site: site, user: user} do
      conn = succeed({:sso, :callback}, user, site, canonical_host())

      assert is_binary(get_session(conn, "user_token"))
      assert get_session(conn, :pending_2fa) == nil
      refute SecondFactorGate.passkey_step_up_owed?(user, site.id, get_session(conn))

      # Turned off, the open session loses the credit on its next request.
      accept_mfa(nil)
      assert SecondFactorGate.passkey_step_up_owed?(user, site.id, get_session(conn))
    end

    test "is still refused on a host where the passkey cannot run", %{site: site, user: user} do
      conn = succeed({:sso, :callback}, user, site)

      assert redirected_to(conn) == "/sign-in"
      assert get_session(conn, "user_token") == nil
    end
  end

  # --- the emailed proof ---------------------------------------------------------

  describe "adding a first factor" do
    setup do
      site = org("k2-enrol")
      policy_row!(site, :editors)
      %{site: site, user: seed_user(%{role: :viewer}) |> member!(site, :editor)}
    end

    test "an operator SSO session must prove its email first, while on",
         %{conn: conn, key: key, site: site, user: user} do
      accept_mfa(@age)
      signed_in = sso(conn, user, mfa(), key)
      session = signed_in |> get_session() |> SignInMarker.enrolment_session()

      assert %{method: "sso", provider: "operator"} = session
      assert EnrolmentProof.decide(user, site.id, session) == :required
      assert {:error, :proof_required} = EnrolmentProof.accept(user, site.id, session, nil)
    end

    test "off, the owner's decision stands: not asked", %{
      conn: conn,
      key: key,
      site: site,
      user: user
    } do
      accept_mfa(nil)
      session = conn |> sso(user, mfa(), key) |> get_session() |> SignInMarker.enrolment_session()

      assert EnrolmentProof.decide(user, site.id, session) == {:not_needed, "not_required"}
    end

    test "a site's own provider is not asked either way", %{site: site, user: user} do
      session = %{jti: "j", method: "sso", provider: "site", signed_in_at: DateTime.utc_now()}

      for age <- [@age, nil] do
        accept_mfa(age)
        assert EnrolmentProof.decide(user, site.id, session) == {:not_needed, "not_required"}
      end
    end

    test "a site's own provider's sign-in says so on its marker", %{site: site, user: user} do
      conn = succeed({:site_sso, :callback}, user, site)
      assert %{method: "sso", provider: "site"} = SignInMarker.read(conn)
    end

    test "an SSO session from before, naming no provider, is asked while on",
         %{site: site, user: user} do
      session = %{jti: "j", method: "sso", provider: nil, signed_in_at: DateTime.utc_now()}

      accept_mfa(@age)
      assert EnrolmentProof.decide(user, site.id, session) == :required
      assert EnrolmentProof.decide(user, site.id, Map.delete(session, :provider)) == :required

      accept_mfa(nil)
      assert EnrolmentProof.decide(user, site.id, session) == {:not_needed, "not_required"}
    end
  end

  # --- a site's own provider -----------------------------------------------------

  describe "a site's own provider" do
    setup do
      accept_mfa(@age)
      :ok
    end

    test "never stands in for the prompt, whatever its record carries" do
      site = org("k2-site-sso")
      user = app_holder() |> member!(site, :editor)
      conn = succeed({:site_sso, :callback}, user, site)

      assert prompted?(conn)
    end

    test "its own mfa claims are not read", %{conn: conn, key: key} do
      site = org("k2-site-sso-http")
      domain = F.unique_domain("k2")
      F.provider!(site)
      F.domain!(site, domain, verified: true)
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :viewer, email: "person@#{domain}")
      member!(user, site, :editor)

      F.stub_provider!(key, %{})
      started = conn |> org_conn(site) |> get(~p"/auth/site-sso")

      query =
        started |> redirected_to(302) |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

      F.stub_provider!(
        key,
        Map.merge(mfa(), %{"email" => "person@#{domain}", "nonce" => query["nonce"]})
      )

      finished =
        started
        |> recycle()
        |> org_conn(site)
        |> get(~p"/auth/site-sso/callback", %{"code" => "c0de", "state" => query["state"]})

      assert prompted?(finished)
    end
  end

  # --- what the review found (ADR 0125) --------------------------------------------

  describe "a session the provider's step let in" do
    setup do
      accept_mfa(@age)
      :ok
    end

    test "proves its email before adding another factor, though its account has one",
         %{conn: conn, key: key} do
      user = app_holder()
      session = conn |> sso(user, mfa(), key) |> get_session() |> SignInMarker.enrolment_session()

      assert %{provider: "operator", provider_second_step?: true} = session
      assert EnrolmentProof.decide(user, nil, session) == :required
      assert {:error, :proof_required} = EnrolmentProof.accept(user, nil, session, nil)
      # No working relay is no way round it: the account has a factor already.
      assert {:error, :proof_required} = EnrolmentProof.accept(user, nil, session, :no_relay)

      # Turned off, say because the provider may be compromised: the session
      # it already let in is still asked.
      accept_mfa(nil)
      assert EnrolmentProof.decide(user, nil, session) == :required
      assert {:error, :proof_required} = EnrolmentProof.accept(user, nil, session, nil)
      assert {:error, :proof_required} = EnrolmentProof.accept(user, nil, session, :no_relay)
    end

    test "can't add a factor through the action, even after the setting is turned off",
         %{conn: conn, key: key} do
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      session = conn |> sso(user, mfa(), key) |> get_session() |> SignInMarker.enrolment_session()
      accept_mfa(nil)

      {:ok, staged} = KilnCMS.Accounts.setup_totp(user, %{}, actor: user)

      assert {:error, error} =
               KilnCMS.Accounts.confirm_totp(
                 staged,
                 %{
                   code: TwoFactorFixtures.current_code(staged.totp_pending_secret),
                   current_code: TwoFactorFixtures.current_code(secret)
                 },
                 actor: staged,
                 context: EnrolmentProof.context(nil, session, nil)
               )

      assert Exception.message(error) =~ "confirm the emailed code before adding a second factor"
    end

    test "does not inherit another sign-in's recovery-code waiver", %{key: key} do
      for stale <- [true, "an-earlier-jti", "earned"] do
        user = app_holder()

        conn =
          build_conn()
          |> init_test_session(%{"totp_recovery_login" => stale})
          |> sso(user, mfa(), key)

        assert is_binary(get_session(conn, "user_token"))
        assert get_session(conn, "totp_recovery_login") == nil
        refute SignInMarker.recovery_login?(conn)
      end
    end

    test "gets no skip from a missing mail relay, so its page stays locked",
         %{conn: conn, key: key} do
      user = app_holder()
      session = conn |> sso(user, mfa(), key) |> get_session() |> SignInMarker.enrolment_session()

      # What a release ships with no mailbox: no relay anywhere.
      put_env(:kiln_cms, KilnCMS.Mailer, adapter: Swoosh.Adapters.Local)
      put_env(:swoosh, :local, false)
      refute KilnCMS.Mail.relay_available?(nil)

      assert EnrolmentProof.send_code(user, nil, session) == {:error, :send_failed}
      assert {:error, :proof_required} = EnrolmentProof.accept(user, nil, session, :no_relay)
    end

    test "is judged again by the collab socket, so turning it off withdraws it" do
      site = org("k2-collab")
      policy_row!(site, :editors)
      user = passkey_editor(site)

      refute KilnCMSWeb.CollabSocket.refused?(user, site.id, :provider)
      accept_mfa(nil)
      assert KilnCMSWeb.CollabSocket.refused?(user, site.id, :provider)
      refute KilnCMSWeb.CollabSocket.refused?(user, site.id, :kiln)
    end
  end

  describe "the recovery-code waiver" do
    test "is earned by a recovery code at Kiln's prompt, for that token only",
         %{conn: conn, key: key} do
      accept_mfa(nil)
      {user, _secret} = TwoFactorFixtures.enabled_user(role: :editor)
      {_user, [code | _]} = TwoFactorFixtures.with_recovery_codes(user)

      verified = conn |> sso(user, %{}, key) |> post(~p"/sign-in/verify", %{"code" => code})

      assert is_binary(get_session(verified, "user_token"))
      assert SignInMarker.recovery_login?(verified)

      # Another account's sign-in in the same browser does not inherit it.
      other = seed_user(%{role: :editor})
      again = verified |> recycle() |> sso(other, %{}, key)
      assert is_binary(get_session(again, "user_token"))
      refute SignInMarker.recovery_login?(again)
      assert get_session(again, "totp_recovery_login") == nil
    end
  end

  describe "Kiln's own prompt after the operator's provider" do
    test "keeps the provider on the session it completes", %{conn: conn, key: key} do
      accept_mfa(nil)
      {user, secret} = TwoFactorFixtures.enabled_user(role: :editor)
      prompted = sso(conn, user, %{}, key)
      assert prompted?(prompted)

      verified =
        post(prompted, ~p"/sign-in/verify", %{"code" => TwoFactorFixtures.current_code(secret)})

      assert is_binary(get_session(verified, "user_token"))
      assert get_session(verified, :sign_in_provider) == nil

      assert %{method: "sso", provider: "operator", sso_second_factor_at: nil} =
               marker = SignInMarker.read(verified)

      assert %DateTime{} = marker.second_factor_at
      assert SignInMarker.enrolment_session(get_session(verified)).provider_second_step? == false
    end

    test "a site's own provider's leaves none" do
      site = org("k2-site-prompt")
      user = app_holder() |> member!(site, :editor)
      conn = succeed({:site_sso, :callback}, user, site)

      assert prompted?(conn)
      assert get_session(conn, :sign_in_provider) == nil
    end
  end
end
