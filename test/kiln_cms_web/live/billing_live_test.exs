defmodule KilnCMSWeb.BillingLiveTest do
  @moduledoc """
  The `/editor/billing` console: mount guards, the degrade-when-unconfigured
  behaviour, and tier CRUD.

  The mount guards carry real weight here — this page can read and rewrite an
  instance-wide payment credential, so the non-admin cases are a security
  assertion, not a UX one.
  """
  use KilnCMSWeb.ConnCase, async: false

  @moduletag :capture_log

  import Phoenix.LiveViewTest

  alias KilnCMS.Accounts.User
  alias KilnCMS.Billing

  @password "password123456"

  defp authed_user(role) do
    email = "billing-live-#{System.unique_integer([:positive])}@example.com"

    Ash.Seed.seed!(User, %{
      email: email,
      hashed_password: Bcrypt.hash_pwd_salt(@password),
      confirmed_at: DateTime.utc_now(),
      role: role
    })

    # A real sign-in, so the user carries the session token
    # `store_in_session/2` needs.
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

  defp configure_billing! do
    settings = Billing.ensure_settings!()

    {:ok, settings} =
      Billing.store_billing_secret(settings, :secret_key, "sk_test_abc", authorize?: false)

    {:ok, settings} =
      Billing.store_billing_secret(settings, :webhook_secret, "whsec_abc", authorize?: false)

    settings
  end

  @disconnect ~s{button[phx-click="clear_credentials"]}

  defp billing_page(conn) do
    {:ok, view, _html} = conn |> log_in(authed_user(:admin)) |> live(~p"/editor/billing")
    view
  end

  # Deleted by another admin, behind the page's back.
  defp gone!(tier),
    do: Billing.destroy_tier!(tier, authorize?: false, tenant: KilnCMS.Accounts.default_org_id())

  defp tier!(attrs \\ %{}) do
    Billing.create_tier!(
      Map.merge(
        %{
          name: "Supporter",
          slug: "supporter-#{System.unique_integer([:positive])}",
          audience: hd(KilnCMS.CMS.Audiences.gated()),
          provider_price_id: "price_#{System.unique_integer([:positive])}"
        },
        attrs
      ),
      authorize?: false,
      tenant: KilnCMS.Accounts.default_org_id()
    )
  end

  describe "mount guards" do
    test "an anonymous visitor is sent to sign-in", %{conn: conn} do
      assert {:error, {:redirect, %{to: "/sign-in"}}} = live(conn, ~p"/editor/billing")
    end

    test "a viewer is bounced", %{conn: conn} do
      conn = log_in(conn, authed_user(:viewer))

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/billing")
    end

    test "an editor is bounced — payment credentials are not an editorial concern", %{conn: conn} do
      conn = log_in(conn, authed_user(:editor))

      assert {:error, {:redirect, %{to: "/access-denied?needs=admin"}}} =
               live(conn, ~p"/editor/billing")
    end

    test "a platform admin mounts", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))

      assert {:ok, _view, html} = live(conn, ~p"/editor/billing")
      assert html =~ "Billing"
    end
  end

  describe "unconfigured instance" do
    test "reports not-configured and disables the connection check", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, _view, html} = live(conn, ~p"/editor/billing")

      assert html =~ "Not configured"
      assert html =~ "no tier is offered"
      # The button must be disabled rather than able to fire a provider call with
      # no credentials.
      assert html =~ "disabled"
    end

    test "creating the settings row does not make billing configured", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, _view, _html} = live(conn, ~p"/editor/billing")

      # Mount calls `ensure_settings!/0`, so a row now exists — but an empty row
      # must never read as configured.
      assert Billing.get_settings()
      refute Billing.configured?()
    end
  end

  describe "credentials" do
    test "storing both secrets flips the status to configured", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      view
      |> form("#secret-secret_key", %{"secret" => %{"value" => "sk_test_abc"}})
      |> render_submit()

      # One secret is not enough — every payment surface gates on BOTH resolving.
      refute Billing.configured?()

      view
      |> form("#secret-webhook_secret", %{"secret" => %{"value" => "whsec_abc"}})
      |> render_submit()

      assert Billing.configured?()
      assert render(view) =~ "Configured"
    end

    test "Test connection verifies via the provider and stamps the row", %{conn: conn} do
      # The stub provider, node-global so the `start_async` task sees it too.
      # Merged into (and restored over) the existing key rather than replacing
      # it: the key also carries config/test.exs's `req_options` Req.Test plug.
      previous = Application.get_env(:kiln_cms, KilnCMS.Billing, [])

      Application.put_env(
        :kiln_cms,
        KilnCMS.Billing,
        Keyword.put(previous, :provider, KilnCMS.StubBillingProvider)
      )

      on_exit(fn ->
        Application.put_env(:kiln_cms, KilnCMS.Billing, previous)
        Application.delete_env(:kiln_cms, :stub_billing_provider)
      end)

      configure_billing!()
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      view |> element(~s{button[phx-click="verify"]}) |> render_click()
      html = render_async(view, 2_000)

      # The stamp went through `Settings`' policy carrying the LiveView's actor
      # (#1309): with the actor thread broken (a nil actor) `verify_credentials/1`
      # refuses up front and neither the render nor the row shows the account.
      assert html =~ "acct_stub"

      settings = Billing.get_settings()
      assert settings.provider_account_id == "acct_stub"
      assert %DateTime{} = settings.last_verified_at
      refute settings.verification_error
    end

    test "disconnect clears the credentials", %{conn: conn} do
      configure_billing!()
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, html} = live(conn, ~p"/editor/billing")

      assert html =~ "Configured"

      render_click(view, "clear_credentials", %{})

      refute Billing.configured?()
      assert render(view) =~ "Not configured"
    end

    test "disconnect is offered for a key that can't be read, and clears it", %{conn: conn} do
      ciphertext = KilnCMS.Keys.Vault.encrypt("sk_test_abc", String.duplicate("other base", 8))
      Ash.Seed.update!(configure_billing!(), %{secret_key_encrypted: ciphertext})
      refute Billing.configured?()

      view = billing_page(conn)
      view |> element(@disconnect) |> render_click()

      assert %{secret_key_encrypted: nil, webhook_secret_encrypted: nil} = Billing.get_settings()
      refute has_element?(view, @disconnect)
      # Testing the connection still takes both keys.
      assert has_element?(view, ~s{button[phx-click="verify"][disabled]})
    end

    test "disconnect is offered with one key of the two, not with none", %{conn: conn} do
      view = billing_page(conn)
      refute has_element?(view, @disconnect)

      view
      |> form("#secret-webhook_secret", %{"secret" => %{"value" => "whsec_abc"}})
      |> render_submit()

      assert has_element?(view, @disconnect)
    end

    test "disconnect is offered for a variable that is gone", %{conn: conn} do
      var = "KILN_TEST_BILLING_#{System.unique_integer([:positive])}"
      System.put_env(var, "sk_test_abc")
      on_exit(fn -> System.delete_env(var) end)

      Billing.configure_billing_key_source!(
        Billing.ensure_settings!(),
        :secret_key,
        :env,
        %{"var" => var},
        authorize?: false
      )

      System.delete_env(var)

      view = billing_page(conn)
      assert has_element?(view, "#key-source-secret_key")
      view |> element(@disconnect) |> render_click()

      assert %{secret_key_provider: :database} = Billing.get_settings()
      refute has_element?(view, "#key-source-secret_key")
      refute has_element?(view, @disconnect)
    end

    # Ash drops a change equal to the record it was given.
    test "disconnect also clears a key another admin stored since the page opened",
         %{conn: conn} do
      Billing.store_billing_secret!(Billing.ensure_settings!(), :secret_key, "sk_test_abc",
        authorize?: false
      )

      view = billing_page(conn)
      configure_billing!()

      view |> element(@disconnect) |> render_click()

      assert %{secret_key_encrypted: nil, webhook_secret_encrypted: nil} = Billing.get_settings()
    end

    test "selecting the env provider swaps in the pointer form", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      html =
        render_click(view, "select_provider", %{"key" => "secret_key", "provider" => "env"})

      assert html =~ "Environment variable name"
      assert html =~ ~s(phx-submit="save_key_source")
    end

    test "a bad env pointer surfaces the operator-facing error", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      render_click(view, "select_provider", %{"key" => "secret_key", "provider" => "env"})

      html =
        view
        |> form("#key-source-secret_key", %{"source" => %{"pointer" => "KILN_DEFINITELY_UNSET"}})
        |> render_submit()

      assert html =~ "KILN_DEFINITELY_UNSET"
      refute Billing.configured?()
    end
  end

  describe "tiers" do
    test "lists existing tiers", %{conn: conn} do
      tier = tier!(%{name: "Patron"})
      conn = log_in(conn, authed_user(:admin))

      {:ok, _view, html} = live(conn, ~p"/editor/billing")

      assert html =~ "Patron"
      assert html =~ tier.provider_price_id
    end

    test "shows an empty state with no tiers", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))

      {:ok, _view, html} = live(conn, ~p"/editor/billing")

      assert html =~ "No tiers yet"
    end

    test "creates a tier", %{conn: conn} do
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      html =
        view
        |> form("#tier-form", %{
          "tier" => %{
            "name" => "Supporter",
            "slug" => "supporter",
            "audience" => to_string(hd(KilnCMS.CMS.Audiences.gated())),
            "provider_price_id" => "price_new",
            "position" => "1",
            "active" => "true"
          }
        })
        |> render_submit()

      assert html =~ "Supporter"
      assert html =~ "price_new"
    end

    test "editing a tier hides the audience field and explains why", %{conn: conn} do
      tier = tier!()
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      html = render_click(view, "edit_tier", %{"id" => tier.id})

      assert html =~ "Edit tier"
      # The audience select must be gone, replaced by the immutability note.
      refute html =~ ~s(name="tier[audience]")
      assert html =~ "can&#39;t change"
    end

    test "deletes a tier", %{conn: conn} do
      tier = tier!(%{name: "Doomed"})
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, html} = live(conn, ~p"/editor/billing")

      assert html =~ "Doomed"

      html = render_click(view, "delete_tier", %{"id" => tier.id})

      refute html =~ "Doomed"
    end

    # #3586: deleting a tier deletes its newsletter segment, and a campaign
    # queued to that segment then fails instead of going out.
    test "the delete confirm says a campaign queued to its segment won't be sent",
         %{conn: conn} do
      tier = tier!(%{name: "Confirmed"})
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      button =
        view |> element("button[phx-click='delete_tier'][phx-value-id='#{tier.id}']") |> render()

      assert button =~
               "Delete this tier? Retiring it is usually safer than deleting. " <>
                 "A newsletter campaign queued to its segment that hasn&#39;t gone out yet won&#39;t be sent."
    end

    # The edit form stayed bound to the deleted tier, so its next save could
    # only fail (#2786). It goes back to adding a tier; another tier's open
    # edit is left alone.
    test "deleting the tier being edited closes its edit form", %{conn: conn} do
      doomed = tier!(%{name: "Doomed"})
      kept = tier!(%{name: "Kept"})
      other = tier!(%{name: "Other"})
      conn = log_in(conn, authed_user(:admin))
      {:ok, view, _html} = live(conn, ~p"/editor/billing")

      render_click(view, "edit_tier", %{"id" => kept.id})
      html = render_click(view, "delete_tier", %{"id" => other.id})
      assert html =~ "Edit tier"
      assert html =~ ~s(value="Kept")

      render_click(view, "edit_tier", %{"id" => doomed.id})
      html = render_click(view, "delete_tier", %{"id" => doomed.id})
      refute html =~ "Edit tier"
      assert html =~ "New tier"
      refute html =~ ~s(value="Doomed")
    end

    # #3409: edit and delete took the tier from the list loaded at mount, so
    # a tier another admin deleted since could still be opened, and its save
    # then failed with no message.
    test "editing a tier another admin deleted says so and reloads", %{conn: conn} do
      tier = tier!(%{name: "Vanished"})
      {:ok, view, html} = live(log_in(conn, authed_user(:admin)), ~p"/editor/billing")
      assert html =~ "Vanished"

      gone!(tier)
      html = render_click(view, "edit_tier", %{"id" => tier.id})

      assert html =~ "That tier no longer exists."
      refute html =~ "Edit tier"
      refute html =~ "Vanished"
    end

    test "editing a tier opens it as stored now, not as the page loaded it", %{conn: conn} do
      tier = tier!(%{name: "Before"})
      {:ok, view, _html} = live(log_in(conn, authed_user(:admin)), ~p"/editor/billing")

      Billing.update_tier!(tier, %{name: "After"},
        authorize?: false,
        tenant: KilnCMS.Accounts.default_org_id()
      )

      html = render_click(view, "edit_tier", %{"id" => tier.id})
      assert html =~ ~s(value="After")
    end

    test "deleting a tier another admin deleted says so and reloads", %{conn: conn} do
      tier = tier!(%{name: "Vanished"})
      {:ok, view, _html} = live(log_in(conn, authed_user(:admin)), ~p"/editor/billing")

      gone!(tier)
      html = render_click(view, "delete_tier", %{"id" => tier.id})

      assert html =~ "That tier no longer exists."
      refute html =~ "Tier deleted."
      refute html =~ "Vanished"
    end

    test "saving an edit of a tier another admin deleted says so and starts over",
         %{conn: conn} do
      tier = tier!(%{name: "Vanished"})
      {:ok, view, _html} = live(log_in(conn, authed_user(:admin)), ~p"/editor/billing")
      render_click(view, "edit_tier", %{"id" => tier.id})

      gone!(tier)

      html = view |> form("#tier-form", %{"tier" => %{"name" => "Renamed"}}) |> render_submit()

      assert html =~ "That tier no longer exists."
      assert html =~ "New tier"
      refute html =~ "Edit tier"
      refute html =~ "Renamed"
    end

    test "only this org's tiers are listed", %{conn: conn} do
      other =
        Ash.Seed.seed!(KilnCMS.Accounts.Organization, %{
          name: "Other",
          slug: "other-#{System.unique_integer([:positive])}"
        })

      Billing.create_tier!(
        %{
          name: "ForeignTier",
          slug: "foreign",
          audience: hd(KilnCMS.CMS.Audiences.gated()),
          provider_price_id: "price_foreign"
        },
        authorize?: false,
        tenant: other.id
      )

      conn = log_in(conn, authed_user(:admin))
      {:ok, _view, html} = live(conn, ~p"/editor/billing")

      refute html =~ "ForeignTier"
    end
  end
end
