defmodule KilnCMSWeb.SiteChallengeLiveTest do
  @moduledoc """
  The console screen behind `/editor/human-verification` (#2505): who is let in,
  the write-only secret, what the status and the key test say, and the ways a
  save, a test or a removal can be refused.

  `KilnCMS.Challenge.SiteSettingsTest` covers the row and the resolver.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes application env
  and an OS variable, both node-wide.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Ecto.Query, only: [from: 2]
  import KilnCMS.ChallengeFixtures
  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.User
  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.CMS

  @moduletag :capture_log

  @password "password1234!"
  @path "/editor/human-verification"

  @valid %{
    "mode" => "inherit",
    "provider" => "turnstile",
    "site_key" => "own-site-key",
    "secret_key" => "very-secret-key"
  }

  setup do
    enable!()
    org = KilnCMS.OrgFixtures.org("scl")
    on_exit(fn -> Cache.bust_site_challenge(org.id) end)
    %{org: org}
  end

  defp user(role) do
    email = "scl-#{role}-#{System.unique_integer([:positive])}@example.com"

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
        %{"email" => email, "password" => @password},
        []
      )

    user
  end

  defp grant(user, org, tier) do
    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: tier
    })

    user
  end

  defp open(conn, org, user \\ nil) do
    conn
    |> org_conn(org)
    |> Phoenix.ConnTest.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user || user(:admin))
    |> live(@path)
  end

  defp page!(conn, org) do
    {:ok, lv, _html} = open(conn, org)
    lv
  end

  # The key fields appear once a provider is picked.
  defp save(lv, params) do
    lv
    |> form("#site-challenge-form", challenge: Map.take(params, ["mode", "provider"]))
    |> render_change()

    lv |> form("#site-challenge-form", challenge: params) |> render_submit()
  end

  defp row(org),
    do:
      org
      |> then(&CMS.list_site_challenge_settings!(tenant: &1, authorize?: false))
      |> List.first()

  defp seed!(org, attrs \\ %{}) do
    CMS.save_site_challenge_settings!(
      Map.merge(
        %{provider: "turnstile", site_key: "own-site-key", secret_key: "very-secret-key"},
        attrs
      ),
      tenant: org,
      actor: KilnCMS.FormFixtures.admin()
    )
  end

  defp status(lv), do: lv |> element("#site-challenge-status") |> render()

  defp siteverify(answer, status \\ 200) do
    Req.Test.stub(Challenge, fn conn ->
      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(answer))
    end)
  end

  describe "access" do
    test "an anonymous visitor and an editor are turned away", %{conn: conn, org: org} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, @path)

      editor = grant(user(:editor), org, :editor)

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} = open(conn, org, editor)
    end

    test "a site admin's save lands on their own site", %{conn: conn, org: org} do
      {:ok, lv, _html} = open(conn, org, grant(user(:editor), org, :admin))
      assert save(lv, @valid) =~ "Human verification saved."
      assert %{provider: "turnstile", site_key: "own-site-key"} = row(org)
    end
  end

  test "the status names whose keys are in use and only this site's hosts",
       %{conn: conn, org: org} do
    enable!(hostnames: ["someone-elses.example.com"])
    lv = page!(conn, org)

    assert status(lv) =~ "The deployment&#39;s Fake keys"
    assert status(lv) =~ "#{org.slug}."
    assert status(lv) =~ "The operator may have allowed others"
    refute render(lv) =~ "someone-elses.example.com"

    save(lv, @valid)
    assert status(lv) =~ "This site&#39;s own"
  end

  test "the secret is never sent back to the page", %{conn: conn, org: org} do
    lv = page!(conn, org)

    lv
    |> form("#site-challenge-form", challenge: %{"provider" => "turnstile"})
    |> render_change()

    refute lv
           |> form("#site-challenge-form", challenge: @valid)
           |> render_change() =~ "very-secret-key"

    # Refused, so the form is drawn again with what was typed.
    refute save(lv, %{@valid | "site_key" => ""}) =~ "very-secret-key"
    refute save(lv, @valid) =~ "very-secret-key"
    assert render(lv) =~ "Saved. Leave blank to keep it."
    refute render(page!(conn, org)) =~ "very-secret-key"
  end

  test "a save from a page drawn before another admin's changes nothing",
       %{conn: conn, org: org} do
    lv = page!(conn, org)
    seed!(org)

    # The page was drawn with no keys, so applying its form would clear them.
    assert lv |> form("#site-challenge-form", challenge: %{"mode" => "off"}) |> render_submit() =~
             "Not saved: these settings have changed"

    assert %{mode: :inherit, provider: "turnstile", secret_encrypted: secret} = row(org)
    assert is_binary(secret)

    # It now shows what is saved, so the next save applies, and a blank secret
    # keeps the stored one.
    assert save(lv, %{@valid | "site_key" => "newer", "secret_key" => ""}) =~ "saved."
    assert %{site_key: "newer", secret_encrypted: ^secret} = row(org)

    assert save(lv, %{@valid | "provider" => "recaptcha", "secret_key" => ""}) =~
             "must be entered again when the provider changes"
  end

  test "with forms off for the deployment, the keys are locked but off and Remove work",
       %{conn: conn, org: org} do
    seed!(org)
    enable!(forms: false)
    lv = page!(conn, org)

    assert has_element?(lv, "#site-challenge-not-allowed")
    assert has_element?(lv, "select[name='challenge[provider]'][disabled]")
    refute has_element?(lv, "#site-challenge-test")

    lv |> form("#site-challenge-form", challenge: %{"mode" => "off"}) |> render_change()
    assert has_element?(lv, "input[name='challenge[site_key]'][disabled]")

    assert lv |> form("#site-challenge-form", challenge: %{"mode" => "off"}) |> render_submit() =~
             "Human verification saved."

    assert %{mode: :off, provider: "turnstile"} = row(org)

    lv |> element("#site-challenge-reset") |> render_click()
    assert row(org) == nil
  end

  test "a secret that can't be read is called out", %{conn: conn, org: org} do
    seed!(org)

    KilnCMS.Repo.update_all(
      from(r in "site_challenge_settings", where: r.org_id == type(^org.id, :binary_id)),
      set: [secret_encrypted: :crypto.strong_rand_bytes(48)]
    )

    lv = page!(conn, org)
    assert has_element?(lv, "#site-challenge-secret-unreadable")

    save(lv, @valid)
    refute has_element?(lv, "#site-challenge-secret-unreadable")
  end

  test "Remove after someone else removed it says so", %{conn: conn, org: org} do
    row = seed!(org)
    lv = page!(conn, org)
    CMS.reset_site_challenge_settings!(row, tenant: org, authorize?: false)

    assert lv |> element("#site-challenge-reset") |> render_click() =~
             "The page now shows what is saved."

    refute has_element?(lv, "#site-challenge-reset")
  end

  describe "Test the saved keys" do
    defp test_keys(lv) do
      lv |> element("#site-challenge-test") |> render_click()
      render_async(lv, 5_000)
      lv |> element("#site-challenge-test-result") |> render()
    end

    test "says what the provider answered", %{conn: conn, org: org} do
      seed!(org)
      lv = page!(conn, org)

      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      assert test_keys(lv) =~ "The provider accepted the secret key."

      siteverify(%{"success" => false, "error-codes" => ["invalid-input-secret"]}, 400)
      assert test_keys(lv) =~ "The provider refused the secret key."

      siteverify(%{}, 503)
      assert test_keys(lv) =~ "this says nothing about the keys"

      # A failed test changes nothing.
      assert %{provider: "turnstile", mode: :inherit} = row(org)
    end

    test "does not claim Google confirmed the secret", %{conn: conn, org: org} do
      seed!(org, %{provider: "recaptcha"})
      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      assert conn |> page!(org) |> test_keys() =~ "it doesn&#39;t say whether"
    end

    test "is limited per site", %{conn: conn, org: org} do
      seed!(org)
      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      lv = page!(conn, org)
      for _ <- 1..6, do: assert(test_keys(lv) =~ "accepted")
      assert test_keys(lv) =~ "Too many tests."
    end

    test "is not offered for a plugin's provider", %{conn: conn, org: org} do
      seed!(org, %{provider: "fake"})
      lv = page!(conn, org)
      refute has_element?(lv, "#site-challenge-test")
      render_click(lv, "test", %{})
      refute_received {:challenge_verify, _, _}
    end

    test "sends nothing for a user who has lost the role", %{conn: conn, org: org} do
      seed!(org)
      test = self()

      Req.Test.stub(Challenge, fn conn ->
        send(test, :called)
        Req.Test.json(conn, %{})
      end)

      member = user(:editor)
      membership = grant_row(member, org)
      {:ok, lv, _html} = open(conn, org, member)
      Ash.Seed.update!(membership, %{role: :editor})

      result = catch_exit_or(fn -> render_click(lv, "test", %{}) end)
      refute_received :called
      refute is_binary(result) and result =~ "accepted"
    end

    defp grant_row(user, org) do
      Ash.Seed.seed!(Accounts.OrgMembership, %{
        user_id: user.id,
        organization_id: org.id,
        role: :admin
      })
    end

    defp catch_exit_or(fun) do
      fun.()
    catch
      :exit, _reason -> :exited
    end
  end
end
