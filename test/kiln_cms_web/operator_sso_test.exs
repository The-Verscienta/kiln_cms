defmodule KilnCMSWeb.OperatorSsoTest do
  @moduledoc """
  The operator's own provider (`OIDC_*`, the `:sso` strategy) over HTTP: PKCE
  on the authorization request and the token exchange beside `state` and
  `nonce`, the way back to the console page asked for, and the sign-in page's
  button. The real strategy and Assent run against
  `KilnCMS.SiteSsoFixtures`'s stub provider.

  `async: false`: the strategy's HTTP adapter and `:sso_oidc` are global.
  """
  use KilnCMSWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias KilnCMS.SiteSsoFixtures, as: F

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

  defp put_label(label) do
    config = Application.fetch_env!(:kiln_cms, :sso_oidc)
    put_env(:kiln_cms, :sso_oidc, Keyword.put(config, :label, label))
  end

  defp start(conn, key) do
    F.stub_provider!(key, %{})
    conn = get(conn, "/auth/user/sso")
    location = redirected_to(conn, 302)
    assert String.starts_with?(location, F.issuer() <> "/authorize?")
    {conn, location |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()}
  end

  defp finish(conn, key, query, claims, state \\ nil) do
    claims =
      Map.merge(
        %{
          "aud" => "kiln-test-client",
          "email" => "operator-sso-#{System.unique_integer([:positive])}@example.com",
          "nonce" => query["nonce"]
        },
        claims
      )

    F.stub_provider!(key, claims, test_pid: self())
    get(conn, "/auth/user/sso/callback", %{"code" => "c0de", "state" => state || query["state"]})
  end

  describe "PKCE" do
    test "the challenge is sent, and the exchange carries its verifier", %{conn: conn, key: key} do
      {conn, query} = start(conn, key)

      assert query["code_challenge_method"] == "S256"
      assert is_binary(query["state"]) and is_binary(query["nonce"])

      conn = finish(conn, key, query, %{})
      assert redirected_to(conn) == "/account"
      assert is_binary(get_session(conn, "user_token"))

      # What a provider that checks PKCE compares.
      assert_received {:token_request, body, _headers}
      verifier = URI.decode_query(body)["code_verifier"]

      assert :sha256 |> :crypto.hash(verifier) |> Base.url_encode64(padding: false) ==
               query["code_challenge"]
    end

    # The stub provider never looks at the challenge or the verifier, and its
    # discovery document does not list PKCE: the sign-in above is one against a
    # provider that ignores it. Pin that the document stays that way.
    test "a provider that does not advertise it is still used" do
      refute Map.has_key?(F.discovery(), "code_challenge_methods_supported")
    end

    test "state and nonce are still checked", %{key: key} do
      {conn, query} = start(build_conn(), key)
      refused = finish(conn, key, query, %{}, "another-state")
      assert redirected_to(refused) == "/sign-in"
      assert get_session(refused, "user_token") == nil

      {conn, query} = start(build_conn(), key)
      refused = finish(conn, key, query, %{"nonce" => "another-nonce"})
      assert redirected_to(refused) == "/sign-in"
      assert get_session(refused, "user_token") == nil
    end
  end

  test "a sign-in goes back to the console page asked for", %{conn: conn, key: key} do
    conn = get(conn, @page)
    assert redirected_to(conn) == "/sign-in"

    {conn, query} = start(conn, key)
    conn = finish(conn, key, query, %{})

    assert redirected_to(conn) == @page
    assert get_session(conn, :return_to) == nil
  end

  describe "the sign-in page's button" do
    test "names the configured provider", %{conn: conn} do
      put_label(" Acme <ID> ")
      {:ok, view, _html} = live(conn, ~p"/sign-in")
      assert has_element?(view, ~s(a[href="/auth/user/sso"]), "Sign in with Acme <ID>")
    end

    test "says single sign-on without one, or with a blank one", %{conn: conn} do
      for label <- [nil, "  "] do
        put_label(label)
        html = conn |> get(~p"/sign-in") |> html_response(200)
        assert html =~ "Sign in with single sign-on"
        refute html =~ "Sign in with Sso"
      end
    end

    test "is translated", %{conn: conn} do
      put_label("Acme")
      conn = conn |> init_test_session(%{"locale" => "fr"}) |> get(~p"/sign-in")

      expected =
        Gettext.with_locale(KilnCMSWeb.Gettext, "fr", fn ->
          KilnCMSWeb.AuthSignIn.sso_button_text("", [])
        end)

      refute expected == "Sign in with Acme"
      assert html_response(conn, 200) =~ expected
    end
  end
end
