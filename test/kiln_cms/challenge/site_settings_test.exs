defmodule KilnCMS.Challenge.SiteSettingsTest do
  @moduledoc """
  A site's own human-verification keys for its public forms (#2505): what the
  row accepts and from whom, which configuration a site's forms end up with, and
  what happens to a submission when the site's settings cannot be used.

  `async: false`: `KilnCMS.ChallengeFixtures.enable!/1` writes application env
  and an OS variable, both node-wide.
  """
  use KilnCMS.DataCase, async: false

  import Ecto.Query, only: [from: 2]
  import ExUnit.CaptureLog
  import KilnCMS.ChallengeFixtures

  alias KilnCMS.Accounts
  alias KilnCMS.Accounts.ThrottleStore
  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.SiteSettings
  alias KilnCMS.CMS
  alias KilnCMS.FormFixtures
  alias KilnCMS.Forms
  alias KilnCMS.OrgFixtures

  @moduletag :capture_log

  @keys %{provider: "turnstile", site_key: "own-site-key", secret_key: "own-secret"}

  setup do
    enable!()
    admin = FormFixtures.admin()
    org = OrgFixtures.org("sch")
    on_exit(fn -> Cache.bust_site_challenge(org.id) end)
    %{admin: admin, org: org, other: OrgFixtures.org("sch-other")}
  end

  defp save!(org, admin, attrs \\ @keys),
    do: CMS.save_site_challenge_settings!(attrs, tenant: org, actor: admin)

  defp member(org, tier) do
    user =
      Ash.Seed.seed!(Accounts.User, %{
        email: "sch-#{System.unique_integer([:positive])}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :viewer
      })

    Ash.Seed.seed!(Accounts.OrgMembership, %{
      user_id: user.id,
      organization_id: org.id,
      role: tier
    })

    user
  end

  defp put_column(org, set) do
    {1, _} =
      KilnCMS.Repo.update_all(
        from(r in "site_challenge_settings", where: r.org_id == type(^org.id, :binary_id)),
        set: set
      )

    Cache.bust_site_challenge(org.id)
  end

  defp row!(org) do
    [row] = CMS.list_site_challenge_settings!(tenant: org, authorize?: false)
    row
  end

  # Answers siteverify, and reports the fields it was sent.
  defp siteverify(answer, status \\ 200) do
    test = self()

    Req.Test.stub(Challenge, fn conn ->
      {:ok, body, conn} = Plug.Conn.read_body(conn)
      send(test, {:siteverify, conn.host, URI.decode_query(body)})

      conn
      |> Plug.Conn.put_resp_content_type("application/json")
      |> Plug.Conn.send_resp(status, Jason.encode!(answer))
    end)
  end

  defp solved(host), do: %{"success" => true, "hostname" => host, "action" => "form"}
  defp host(org), do: "#{org.slug}.#{KilnCMSWeb.Tenant.base_host()}"

  defp form!(org, admin),
    do: FormFixtures.form!(%{challenge: :always}, actor: admin, tenant: org)

  defp submit!(form, org, params) do
    {:ok, active} = {:ok, Forms.get_active(form.slug, org.id)}
    {:ok, submission} = Forms.submit(active, Map.put(params, "email", "a@b.co"))
    submission
  end

  describe "who may write it" do
    test "a site's own admin may, on that site only", %{org: org, other: other} do
      admin = member(org, :admin)

      assert {:ok, row} = CMS.save_site_challenge_settings(@keys, tenant: org, actor: admin)

      assert {:error, %Ash.Error.Forbidden{}} =
               CMS.save_site_challenge_settings(@keys, tenant: other, actor: admin)

      assert {:ok, row} =
               CMS.update_site_challenge_settings(row, %{mode: :off}, tenant: org, actor: admin)

      assert :ok = CMS.reset_site_challenge_settings(row, tenant: org, actor: admin)
    end

    test "nobody else may save, change, remove or read it", %{org: org, other: other} = ctx do
      row = save!(org, ctx.admin)

      for actor <- [nil, member(org, :viewer), member(org, :editor), member(other, :admin)] do
        opts = [tenant: org, actor: actor]

        assert {:error, %Ash.Error.Forbidden{}} = CMS.save_site_challenge_settings(@keys, opts)

        assert {:error, %Ash.Error.Forbidden{}} =
                 CMS.update_site_challenge_settings(row, %{mode: :off}, opts)

        assert {:error, %Ash.Error.Forbidden{}} = CMS.reset_site_challenge_settings(row, opts)
        refute CMS.can_update_site_challenge_settings?(actor, row, tenant: org)
        refute match?({:ok, [_ | _]}, CMS.list_site_challenge_settings(opts))
      end

      assert row!(org).mode == :inherit
    end
  end

  describe "what a save keeps" do
    test "the secret is encrypted and in no inspection of the row", ctx do
      row = save!(ctx.org, ctx.admin)

      refute row.secret_encrypted =~ "own-secret"
      refute inspect(row) =~ "own-secret"
      assert {:ok, "own-secret"} = ctx.org.id |> SiteSettings.for_org() |> SiteSettings.secret()
    end

    test "a blank secret keeps the stored one, with a new site key too", ctx do
      row = save!(ctx.org, ctx.admin)

      CMS.update_site_challenge_settings!(row, %{site_key: "newer", secret_key: ""},
        tenant: ctx.org,
        actor: ctx.admin
      )

      config = SiteSettings.for_org(ctx.org.id)
      assert config.site_key == "newer"
      assert {:ok, "own-secret"} = SiteSettings.secret(config)
    end

    test "a second save without a secret does not blank it", ctx do
      save!(ctx.org, ctx.admin)

      # The page read "no row" and lost the race: it creates, so it is asked for a
      # secret instead of overwriting one it never saw.
      assert {:error, _} =
               CMS.save_site_challenge_settings(%{@keys | secret_key: nil},
                 tenant: ctx.org,
                 actor: ctx.admin
               )

      assert {:ok, "own-secret"} =
               ctx.org.id |> SiteSettings.for_org() |> SiteSettings.secret()
    end

    test "a changed provider needs its own secret", ctx do
      row = save!(ctx.org, ctx.admin)
      opts = [tenant: ctx.org, actor: ctx.admin]

      assert {:error, error} =
               CMS.update_site_challenge_settings(row, %{provider: "recaptcha"}, opts)

      assert Exception.message(error) =~ "must be entered again when the provider changes"

      CMS.update_site_challenge_settings!(
        row,
        %{provider: "recaptcha", secret_key: "google-secret"},
        opts
      )

      assert {:ok, "google-secret"} =
               ctx.org.id |> SiteSettings.for_org() |> SiteSettings.secret()
    end

    test "a provider without a site key or a secret is refused", ctx do
      opts = [tenant: ctx.org, actor: ctx.admin]

      for missing <- [:site_key, :secret_key] do
        assert {:error, error} =
                 CMS.save_site_challenge_settings(Map.delete(@keys, missing), opts)

        assert Exception.message(error) =~ "is required for this provider"
      end
    end

    test "the secret typed as the site key, or keys with no provider, are refused", ctx do
      opts = [tenant: ctx.org, actor: ctx.admin]

      assert {:error, error} =
               CMS.save_site_challenge_settings(%{@keys | site_key: "own-secret"}, opts)

      assert Exception.message(error) =~ "must not be the secret key"

      assert {:error, error} =
               CMS.save_site_challenge_settings(Map.delete(@keys, :provider), opts)

      assert Exception.message(error) =~ "must be chosen"
    end

    test "clearing the provider clears the keys with it", ctx do
      row = save!(ctx.org, ctx.admin)

      row =
        CMS.update_site_challenge_settings!(row, %{provider: nil},
          tenant: ctx.org,
          actor: ctx.admin
        )

      assert %{site_key: nil, secret_encrypted: nil} = row
      assert {:operator, %{source: :operator}} = SiteSettings.resolve(ctx.org.id)
    end

    test "every save is in the audit log, without the secret", ctx do
      row = save!(ctx.org, ctx.admin)
      CMS.reset_site_challenge_settings!(row, tenant: ctx.org, actor: ctx.admin)

      events =
        KilnCMS.Security.Event
        |> Ash.read!(authorize?: false, tenant: ctx.org)
        |> Enum.filter(&(&1.type == :org_setting_changed))

      assert length(events) == 2
      refute inspect(events, limit: :infinity, printable_limit: :infinity) =~ "own-secret"
    end
  end

  describe "the operator's ceiling" do
    test "while forms are off, keys can't be set or changed, but off and Remove work", ctx do
      row = save!(ctx.org, ctx.admin)
      opts = [tenant: ctx.org, actor: ctx.admin]
      enable!(forms: false)

      for attrs <- [
            %{provider: "recaptcha", secret_key: "x"},
            %{site_key: "y"},
            %{secret_key: "z"}
          ] do
        assert {:error, error} = CMS.update_site_challenge_settings(row, attrs, opts)
        assert Exception.message(error) =~ "the operator has turned human verification off"
      end

      assert {:error, _} =
               CMS.save_site_challenge_settings(@keys, tenant: ctx.other, actor: ctx.admin)

      assert {:ok, row} = CMS.update_site_challenge_settings(row, %{mode: :off}, opts)
      assert :ok = CMS.reset_site_challenge_settings(row, opts)
    end

    test "saved keys are not used while forms are off or the kill switch is on", ctx do
      save!(ctx.org, ctx.admin)

      for off <- [[forms: false], [disabled: true]] do
        enable!(off)
        assert {:not_allowed, config} = SiteSettings.resolve(ctx.org.id)
        refute Challenge.forms_available?(config)
      end
    end

    test "only the built-in providers and the one the operator named are offered", ctx do
      ids = fn -> Enum.map(Challenge.site_providers(), &elem(&1, 0)) end

      assert Enum.sort(ids.()) == ["fake", "recaptcha", "turnstile"]

      enable!(provider: "turnstile")
      assert Enum.sort(ids.()) == ["recaptcha", "turnstile"]

      assert {:error, error} =
               CMS.save_site_challenge_settings(%{@keys | provider: "fake"},
                 tenant: ctx.org,
                 actor: ctx.admin
               )

      assert Exception.message(error) =~ "isn't a provider this deployment offers"
    end
  end

  describe "which configuration a site's forms get" do
    test "no row, or no site: the operator's, as before", ctx do
      assert SiteSettings.resolve(ctx.org.id) == {:operator, Challenge.config()}
      assert SiteSettings.for_org(nil) == Challenge.config()
      assert SiteSettings.for_form(%{challenge: :always}) == Challenge.config()
    end

    test "its own keys, and nothing changes for another site", ctx do
      save!(ctx.org, ctx.admin)

      assert {:site, config} = SiteSettings.resolve(ctx.org.id)
      assert %{site_key: "own-site-key", descriptor: %{id: "turnstile"}} = config
      assert SiteSettings.resolve(ctx.other.id) == {:operator, Challenge.config()}
    end

    test "its own keys while the operator has no provider", ctx do
      enable!(provider: nil, site_key: nil)
      assert {:none, _} = SiteSettings.resolve(ctx.org.id)

      save!(ctx.org, ctx.admin)
      assert {:site, config} = SiteSettings.resolve(ctx.org.id)
      assert Challenge.forms_available?(config)
      # Sign-in and registration are the operator's alone.
      assert Challenge.config().site_key == nil
    end

    test "off for the site: no form asks, and Remove goes back to the operator's", ctx do
      row = save!(ctx.org, ctx.admin, %{mode: :off})
      form = form_with_check_seeded(ctx.org, ctx.admin)

      assert {:site_off, config} = SiteSettings.resolve(ctx.org.id)
      refute Challenge.form_required?(config, form)
      assert %{status: :new, challenge: nil} = submit!(form, ctx.org, %{})

      CMS.reset_site_challenge_settings!(row, tenant: ctx.org, actor: ctx.admin)
      assert {:operator, _} = SiteSettings.resolve(ctx.org.id)
      assert %{status: :spam, challenge: :missing} = submit!(form, ctx.org, %{})
    end

    test "a save reaches the forms at once", ctx do
      row = save!(ctx.org, ctx.admin)
      assert SiteSettings.for_org(ctx.org.id).site_key == "own-site-key"

      CMS.update_site_challenge_settings!(row, %{site_key: "next"},
        tenant: ctx.org,
        actor: ctx.admin
      )

      assert SiteSettings.for_org(ctx.org.id).site_key == "next"
    end

    test "a form can be set to ask on a site with its own keys, not on one that has it off",
         ctx do
      enable!(provider: nil, site_key: nil)
      save!(ctx.org, ctx.admin)
      assert %{challenge: :always} = form!(ctx.org, ctx.admin)

      save!(ctx.other, ctx.admin, %{mode: :off})

      assert_raise Ash.Error.Invalid, ~r/isn't available for this site's forms/, fn ->
        form!(ctx.other, ctx.admin)
      end
    end
  end

  # `:always` set while it was available, then stored under a site that is off.
  defp form_with_check_seeded(org, admin) do
    form = FormFixtures.form!(%{}, actor: admin, tenant: org)

    KilnCMS.Repo.update_all(
      from(f in "forms", where: f.id == type(^form.id, :binary_id)),
      set: [challenge: "always"]
    )

    CMS.get_form!(form.id, tenant: org, authorize?: false)
  end

  describe "verifying a submission" do
    test "uses the site's own secret, and another site's form the operator's", ctx do
      save!(ctx.org, ctx.admin)
      siteverify(solved(host(ctx.org)))

      theirs = form!(ctx.org, ctx.admin)

      assert %{challenge: :passed, status: :new} =
               submit!(theirs, ctx.org, %{"_kiln_challenge" => "tok"})

      assert_received {:siteverify, "challenges.cloudflare.com", fields}
      assert fields == %{"secret" => "own-secret", "response" => "tok"}
      refute_received {:challenge_verify, _, _}

      ours = form!(ctx.other, ctx.admin)
      assert %{challenge: :passed} = submit!(ours, ctx.other, %{"_kiln_challenge" => "pass"})
      assert_received {:challenge_verify, "pass", _}
      refute_received {:siteverify, _, _}
    end

    test "with own keys, only the site's hosts and the operator's listed ones count", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)
      enable!(hostnames: ["shop.example.com"])

      for {host, outcome} <- [
            {host(ctx.org), :passed},
            {"shop.example.com", :passed},
            {host(ctx.other), :wrong_host},
            {"evil.example.net", :wrong_host}
          ] do
        siteverify(solved(host))

        assert {host, submit!(form, ctx.org, %{"_kiln_challenge" => "t"}).challenge} ==
                 {host, outcome}
      end
    end

    test "on the operator's keys, any host the deployment serves still counts", ctx do
      form = form!(ctx.org, ctx.admin)

      assert %{challenge: :passed} =
               submit!(form, ctx.org, %{"_kiln_challenge" => "host:" <> host(ctx.other)})
    end

    test "a refused secret holds the entry and is logged with the site, not the key", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)

      # Turnstile answers a wrong secret with a 400.
      siteverify(%{"success" => false, "error-codes" => ["invalid-input-secret"]}, 400)

      log =
        capture_log(fn ->
          assert %{challenge: :unavailable, status: :spam} =
                   submit!(form, ctx.org, %{"_kiln_challenge" => "t"})
        end)

      assert log =~ ctx.org.id
      refute log =~ "own-secret"
    end

    test "Google refusing one site's visitors says nothing about the operator's keys", ctx do
      save!(ctx.org, ctx.admin, %{@keys | provider: "recaptcha"})
      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      config = SiteSettings.for_org(ctx.org.id)

      # The counter's window is fixed and epoch-aligned: don't straddle two.
      window = :timer.minutes(5)
      left = window - rem(System.system_time(:millisecond), window)
      if left < :timer.seconds(10), do: Process.sleep(left + 50)

      count = &ThrottleStore.Local.get({:challenge_recaptcha_answers, &1}, window)

      before = count.(:operator)

      log =
        capture_log(fn ->
          for _ <- 1..20, do: Challenge.verify(config, "t", :form, hostname?: fn _ -> true end)
        end)

      assert log =~ ctx.org.id
      refute log =~ "CHALLENGE_SECRET_KEY"
      refute log =~ "own-secret"
      assert count.(config.source) == 20
      assert count.(:operator) == before
    end

    test "a site's failing keys open no outage window for sign-in", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)
      siteverify(%{"error" => "down"}, 503)

      for _ <- 1..5 do
        assert %{challenge: :unavailable} =
                 submit!(form, ctx.org, %{"_kiln_challenge" => "t"})
      end

      refute Challenge.outage?()
      assert %{descriptor: %{id: "fake"}, site_key: "test-site-key"} = Challenge.config()
    end
  end

  describe "settings that can't be used" do
    test "a secret that no longer decrypts: the widget stays, entries are held", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)
      put_column(ctx.org, secret_encrypted: :crypto.strong_rand_bytes(48))
      siteverify(solved(host(ctx.org)))

      assert {:site, config} = SiteSettings.resolve(ctx.org.id)
      assert SiteSettings.secret(config) == {:error, :unreadable}
      refute SiteSettings.secret_readable?(row!(ctx.org))

      assert %{challenge: :unavailable, status: :spam} =
               submit!(form, ctx.org, %{"_kiln_challenge" => "t"})

      refute_received {:siteverify, _, _}
      refute_received {:challenge_verify, _, _}
    end

    test "a secret stored beside another provider's name is not sent there", ctx do
      save!(ctx.org, ctx.admin)
      put_column(ctx.org, provider: "recaptcha")

      assert {:error, :unreadable} =
               ctx.org.id |> SiteSettings.for_org() |> SiteSettings.secret()
    end

    test "a provider that is gone: still required, held whatever was sent", ctx do
      save!(ctx.org, ctx.admin, %{@keys | provider: "fake"})
      form = form!(ctx.org, ctx.admin)
      enable!(provider: "turnstile")

      assert {:held, %{held: :provider_gone} = config} = SiteSettings.resolve(ctx.org.id)
      assert_held(form, ctx.org, config)
      refute SiteSettings.transient?(config)

      # The row can still be switched off.
      assert {:ok, _} =
               CMS.update_site_challenge_settings(row!(ctx.org), %{mode: :off},
                 tenant: ctx.org,
                 actor: ctx.admin
               )
    end

    test "a row that can't be read: still required, held whatever was sent", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)
      break_reads(ctx.org)

      assert {:held, %{held: :settings_unreadable} = config} = SiteSettings.resolve(ctx.org.id)
      assert_held(form, ctx.org, config)
      assert SiteSettings.transient?(config)
    end

    test "a row that fails only when the secret is read holds the entry", ctx do
      save!(ctx.org, ctx.admin)
      form = form!(ctx.org, ctx.admin)
      assert {:site, config} = SiteSettings.resolve(ctx.org.id)
      siteverify(solved(host(ctx.org)))
      break_reads(ctx.org, bust?: false)

      assert SiteSettings.secret(config) == {:error, :settings_unreadable}

      assert %{challenge: :unavailable, status: :spam} =
               submit!(form, ctx.org, %{"_kiln_challenge" => "t"})

      refute_received {:siteverify, _, _}
    end

    test "keys changed behind a node's cache hold the entry and drop the cache", ctx do
      save!(ctx.org, ctx.admin)
      # The save's own broadcast comes back to this node too, and would drop what
      # the next line caches.
      :sys.get_state(KilnCMS.Cache.ClusterBust)
      stale = SiteSettings.for_org(ctx.org.id)

      KilnCMS.Repo.update_all(
        from(r in "site_challenge_settings",
          where: r.org_id == type(^ctx.org.id, :binary_id)
        ),
        set: [site_key: "moved-on"]
      )

      assert SiteSettings.for_org(ctx.org.id).site_key == "own-site-key"
      assert SiteSettings.secret(stale) == {:error, :changed}
      assert SiteSettings.for_org(ctx.org.id).site_key == "moved-on"
    end

    # A rolling deploy starts this release before its migration has run.
    test "a missing table reads as no row", ctx do
      form = form!(ctx.org, ctx.admin)
      KilnCMS.Repo.query!("ALTER TABLE site_challenge_settings RENAME TO scs_elsewhere")
      Cache.bust_site_challenge(ctx.org.id)

      assert SiteSettings.resolve(ctx.org.id) == {:operator, Challenge.config()}
      assert form.challenge == :always
    end
  end

  defp assert_held(form, org, config) do
    assert Challenge.form_required?(config, form)
    refute Challenge.forms_available?(config)

    for params <- [%{}, %{"_kiln_challenge" => "pass"}, %{"_kiln_challenge" => %{"a" => "b"}}] do
      assert %{challenge: :unavailable, status: :spam} = submit!(form, org, params)
    end

    refute_received {:siteverify, _, _}
    refute_received {:challenge_verify, _, _}
  end

  # A mode that names no existing atom fails Ash's cast, and so the read, on a
  # real row.
  defp break_reads(org, opts \\ []) do
    KilnCMS.Repo.query!(
      "ALTER TABLE site_challenge_settings DROP CONSTRAINT site_challenge_settings_mode_must_be_known"
    )

    KilnCMS.Repo.update_all(
      from(r in "site_challenge_settings", where: r.org_id == type(^org.id, :binary_id)),
      set: [mode: "no-such-mode"]
    )

    if Keyword.get(opts, :bust?, true), do: Cache.bust_site_challenge(org.id)
  end

  describe "testing the saved keys" do
    test "says only what the provider's answer showed", ctx do
      save!(ctx.org, ctx.admin)

      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      assert SiteSettings.test_keys(ctx.org.id) == :accepted
      assert_received {:siteverify, _, %{"secret" => "own-secret"}}

      siteverify(%{"success" => false, "error-codes" => ["invalid-input-secret"]}, 400)
      assert SiteSettings.test_keys(ctx.org.id) == :refused

      siteverify(%{"error" => "down"}, 503)
      assert SiteSettings.test_keys(ctx.org.id) == :unreachable
      refute Challenge.outage?()

      put_column(ctx.org, secret_encrypted: :crypto.strong_rand_bytes(48))
      assert SiteSettings.test_keys(ctx.org.id) == :unreadable
    end

    test "Google answering proves nothing about the secret", ctx do
      save!(ctx.org, ctx.admin, %{@keys | provider: "recaptcha"})
      siteverify(%{"success" => false, "error-codes" => ["invalid-input-response"]})
      assert SiteSettings.test_keys(ctx.org.id) == :reached
    end

    test "nothing to test: no keys, a plugin's provider, or forms off", ctx do
      assert SiteSettings.test_keys(ctx.org.id) == :not_testable

      save!(ctx.org, ctx.admin, %{@keys | provider: "fake"})
      assert SiteSettings.test_keys(ctx.org.id) == :not_testable

      save!(ctx.other, ctx.admin)
      enable!(forms: false)
      assert SiteSettings.test_keys(ctx.other.id) == :not_testable
      refute_received {:siteverify, _, _}
    end
  end
end
