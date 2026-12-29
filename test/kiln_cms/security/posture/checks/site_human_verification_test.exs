defmodule KilnCMS.Security.Posture.Checks.SiteHumanVerificationTest do
  @moduledoc """
  `core.site_human_verification` (#4097) against the site's real settings row
  and security log: what is wrong is said without a submission and without
  asking the provider, a site with no keys of its own hears nothing, and what
  can't be read is unknown rather than OK.

  `async: false`: the operator's human-verification configuration is
  application env.
  """
  use KilnCMS.DataCase, async: false

  # The unreadable cases log the failed read on purpose.
  @moduletag :capture_log

  import Ecto.Query, only: [from: 2]
  import KilnCMS.OrgFixtures, only: [org: 1]
  import KilnCMS.PostureFixtures

  import KilnCMS.Test.FailingReads,
    only: [count_reads: 2, error_reads: 2, fail_reads: 2]

  alias KilnCMS.Cache
  alias KilnCMS.Challenge
  alias KilnCMS.Challenge.UnusableSettings
  alias KilnCMS.ChallengeFixtures
  alias KilnCMS.CMS
  alias KilnCMS.OrgSettings
  alias KilnCMS.Repo
  alias KilnCMS.Security
  alias KilnCMS.Security.Posture.Checks.SiteHumanVerification
  alias KilnCMS.Security.Posture.Registry

  @secret "own-secret-value"
  @site_key "own-site-key"
  @fix "/editor/human-verification"

  setup do
    test = self()

    # Any request to a provider is told to the test, and refused.
    Req.Test.stub(Challenge, fn conn ->
      send(test, :provider_asked)
      Plug.Conn.send_resp(conn, 500, "")
    end)

    site = org("pfshv")
    on_exit(fn -> Cache.bust_site_challenge(site.id) end)
    %{site: site, admin: user(:admin)}
  end

  defp save!(ctx, attrs \\ %{}) do
    %{provider: "turnstile", site_key: @site_key, secret_key: @secret}
    |> Map.merge(attrs)
    |> CMS.save_site_challenge_settings!(tenant: ctx.site, actor: ctx.admin)
  end

  defp break_secret(ctx) do
    {1, _} =
      Repo.update_all(
        from(r in "site_challenge_settings", where: r.org_id == type(^ctx.site.id, :binary_id)),
        set: [secret_encrypted: :crypto.strong_rand_bytes(48)]
      )
  end

  defp lose_provider(ctx) do
    ChallengeFixtures.enable!()
    save!(ctx, %{provider: "fake"})
    ChallengeFixtures.enable!(provider: "turnstile")
  end

  defp refuse_secret(ctx) do
    form = KilnCMS.FormFixtures.form!(%{challenge: :always}, actor: ctx.admin, tenant: ctx.site)
    assert UnusableSettings.record(form, :secret_refused, DateTime.utc_now()) == :recorded
  end

  defp run(ctx), do: SiteHumanVerification.run(context(ctx.site))

  test "keys that can be used: OK, naming the provider and never a key", ctx do
    save!(ctx)
    assert %{status: :pass, fix_path: @fix, facts: facts} = result = run(ctx)

    assert facts == %{own_settings: true, provider: "turnstile"}
    refute inspect(result) =~ @secret
    refute inspect(result) =~ @site_key
    refute_received :provider_asked
  end

  describe "without a submission" do
    test "a provider that is gone", ctx do
      lose_provider(ctx)

      assert %{status: :warn, summary: summary, fix_path: @fix, facts: facts} = run(ctx)
      assert summary =~ "no longer available"
      assert facts == %{own_settings: true, provider: "fake", reason: "provider_gone"}

      # It said so by itself: nothing was recorded, and nobody was asked.
      assert Security.list_events!(%{type: :form_check_unusable},
               actor: ctx.admin,
               tenant: ctx.site.id
             ) == []

      refute_received :provider_asked
    end

    test "a saved secret that doesn't decrypt", ctx do
      save!(ctx)
      break_secret(ctx)

      assert %{status: :warn, summary: summary, facts: facts} = run(ctx)
      assert summary =~ "saved secret key can't be read"
      assert facts == %{own_settings: true, provider: "turnstile", reason: "secret_unreadable"}
      refute_received :provider_asked
    end
  end

  test "a secret the provider refused on a submission, until the settings are saved", ctx do
    save!(ctx)
    refuse_secret(ctx)

    assert %{status: :warn, summary: summary, facts: facts} = run(ctx)
    assert summary =~ "refused this site's saved secret key"
    assert facts == %{own_settings: true, provider: "turnstile", reason: "secret_refused"}
    refute_received :provider_asked

    save!(ctx, %{site_key: "another-site-key"})
    assert %{status: :pass} = run(ctx)
  end

  describe "not applicable:" do
    test "a site with no settings, whatever the operator's are", ctx do
      assert %{status: :n_a, facts: %{own_settings: false}} = run(ctx)

      ChallengeFixtures.enable!(provider: "no-such-provider")
      assert %{status: :n_a} = run(ctx)
    end

    test "a site that turned the check off, keeping broken keys", ctx do
      save!(ctx, %{mode: :off})
      break_secret(ctx)
      assert %{status: :n_a} = run(ctx)
    end

    test "an operator who has it off for forms", ctx do
      save!(ctx)
      break_secret(ctx)
      ChallengeFixtures.enable!(forms: false)
      assert %{status: :n_a} = run(ctx)
    end
  end

  test "another site's unusable settings are not this site's", ctx do
    other = %{ctx | site: org("pfshv-other")}
    save!(other)
    refuse_secret(other)
    break_secret(other)
    save!(ctx)

    assert %{status: :pass} = run(ctx)
    assert %{status: :warn} = run(other)
  end

  describe "what can't be read is unknown, never OK:" do
    test "the settings, refused or with the database down", ctx do
      save!(ctx)

      for result <- [
            OrgSettings.with_actor(nil, fn -> run(ctx) end),
            error_reads(:site_challenge_settings, fn -> run(ctx) end),
            fail_reads(:site_challenge_settings, fn -> run(ctx) end)
          ] do
        assert %{status: :unknown, summary: summary} = result
        assert summary =~ "settings could not be read"
      end
    end

    test "the security log, refused or with the database down", ctx do
      save!(ctx)

      for result <- [
            Security.with_actor(nil, fn -> run(ctx) end),
            error_reads(:event, fn -> run(ctx) end)
          ] do
        assert %{status: :unknown, summary: summary} = result
        assert summary =~ "security log could not be read"
      end
    end
  end

  test "it costs one read of the settings and one of the log", ctx do
    save!(ctx)
    assert count_reads(:site_challenge_settings, fn -> run(ctx) end) == 1
    assert count_reads(:event, fn -> run(ctx) end) == 1
  end

  test "the site's admin gets the line; another site's admin does not", ctx do
    lose_provider(ctx)
    admin = member!(user(:viewer), ctx.site, :admin)
    outsider = member!(user(:viewer), org("pfshv-out"), :admin)

    assert {:ok, report} = Security.run_posture(%{}, actor: admin, tenant: ctx.site)
    line = Enum.find(report.entries, &(&1.id == "core.site_human_verification"))
    assert %{status: :warn, scope: :site} = line
    assert line.result.facts["reason"] == "provider_gone"

    assert {:error, %Ash.Error.Forbidden{}} =
             Security.run_posture(%{}, actor: outsider, tenant: ctx.site)
  end

  test "is a conforming core site check" do
    assert SiteHumanVerification in Registry.core()
    assert SiteHumanVerification.scope() == :site
    assert Kiln.Security.Check.conformance(SiteHumanVerification) == :ok
  end

  # One over 300 characters is cut before it is shown
  # (`Kiln.Security.Check.Result`).
  for reason <- [:lose_provider, :break_secret, :refuse_secret] do
    test "#{reason} is told in full, in the reader's language", ctx do
      case unquote(reason) do
        :lose_provider ->
          lose_provider(ctx)

        :break_secret ->
          save!(ctx)
          break_secret(ctx)

        :refuse_secret ->
          save!(ctx)
          refuse_secret(ctx)
      end

      summaries =
        for locale <- ~w(en es fr),
            do: Gettext.with_locale(KilnCMSWeb.Gettext, locale, fn -> run(ctx).summary end)

      assert length(Enum.uniq(summaries)) == 3
      assert Enum.all?(summaries, &(String.length(&1) <= 300))
    end
  end
end
