defmodule KilnCMS.Security.Posture.Checks.HumanVerificationTest do
  @moduledoc """
  `core.human_verification` (#2252), read through `KilnCMS.Challenge.config/0`.

  `async: false`: the configuration is application env (and the fixture's
  secret an OS variable), both node-wide.
  """
  use ExUnit.Case, async: false

  import KilnCMS.PostureFixtures, only: [context: 1]

  alias KilnCMS.ChallengeFixtures
  alias KilnCMS.Security.Posture.Checks.HumanVerification

  @moduletag :capture_log

  defp run, do: HumanVerification.run(context(nil))

  defp merge!(opts) do
    Application.put_env(
      :kiln_cms,
      KilnCMS.Challenge,
      Keyword.merge(Application.get_env(:kiln_cms, KilnCMS.Challenge, []), opts)
    )

    KilnCMS.Challenge.reset_cache()
  end

  defp config_warnings!(warnings) do
    original = Application.get_env(:kiln_cms, :config_warnings)
    Application.put_env(:kiln_cms, :config_warnings, warnings)

    ExUnit.Callbacks.on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, :config_warnings, original),
        else: Application.delete_env(:kiln_cms, :config_warnings)
    end)
  end

  test "a usable provider that challenges every door passes" do
    ChallengeFixtures.enable!(api_sign_in: true)

    assert %{status: :pass, facts: %{provider: "fake", sign_in: "adaptive", api_sign_in: true}} =
             run()
  end

  test "a usable provider that leaves the sign-in API exempt warns, with the signal's thresholds" do
    ChallengeFixtures.enable!()

    result = run()
    assert result.status == :warn
    assert result.summary =~ "sign-ins through the API aren't (CHALLENGE_API_SIGN_IN=false)"
    assert result.summary =~ "per account, address and network"
    assert result.summary =~ "the installation-wide check stays on the browser sign-in"
    refute result.summary =~ "later release"

    assert %{
             provider: "fake",
             api_sign_in: false,
             api_sign_in_setting: "false",
             failed_sign_in_network_threshold: 10,
             failed_sign_in_instance_threshold: 50,
             failed_sign_in_instance_failures: 500,
             failed_sign_in_window_minutes: 15
           } = result.facts
  end

  test "CHALLENGE_API_SIGN_IN unset with a usable provider warns that its default will change" do
    ChallengeFixtures.enable!(api_sign_in: :unset)

    result = run()
    assert result.status == :warn
    assert result.summary =~ "because CHALLENGE_API_SIGN_IN isn't set"
    assert result.summary =~ "A later release will ask them by default"

    assert result.summary =~
             "set it to true to ask them now, or to false to keep today's behaviour"

    assert %{api_sign_in: false, api_sign_in_setting: "unset"} = result.facts
  end

  test "an unreadable CHALLENGE_API_SIGN_IN is named, not taken either way" do
    ChallengeFixtures.enable!(api_sign_in: :unset)
    config_warnings!([{"CHALLENGE_API_SIGN_IN", "yes please", :boolean}])

    result = run()
    assert result.status == :warn
    assert result.summary =~ "CHALLENGE_API_SIGN_IN is set to a value that can't be read"
    assert %{api_sign_in: false, api_sign_in_setting: "unrecognized"} = result.facts
  end

  test "an unreadable value of another variable says nothing about this one" do
    ChallengeFixtures.enable!(api_sign_in: :unset)
    config_warnings!([{"CHALLENGE_FORMS", "maybe", :boolean}])

    assert %{api_sign_in_setting: "unset"} = run().facts
  end

  test "CHALLENGE_API_SIGN_IN=true passes and says it was set" do
    ChallengeFixtures.enable!(api_sign_in: true)
    assert %{status: :pass, facts: %{api_sign_in_setting: "true"}} = run()
  end

  test "registration challenges alone pass: no sign-in door is challenged to leave exempt" do
    ChallengeFixtures.enable!(sign_in: :off)
    assert %{status: :pass, facts: %{sign_in: "off"}} = run()
  end

  test "the kill switch warns" do
    ChallengeFixtures.enable!()
    merge!(disabled: true)

    assert %{status: :warn, facts: %{kill_switch: true}} = run()
  end

  test "a named provider nobody installed warns" do
    ChallengeFixtures.enable!()
    merge!(provider: "nobody")

    result = run()
    assert result.status == :warn
    assert result.summary =~ "can't be used"
  end

  test "a usable provider switched off for both sign-in and registration warns" do
    ChallengeFixtures.enable!(sign_in: :off, registration: :off)

    result = run()
    assert result.status == :warn
    assert result.summary =~ "switched off for both"
    assert result.facts == %{provider: "fake", sign_in: "off", registration: "off"}
  end

  test "no provider warns, and says failed sign-ins are only detected and alerted on" do
    result = run()
    assert %{status: :warn, facts: %{provider: nil, kill_switch: false}} = result
    assert result.summary =~ "detected and alerted on, but not challenged"
    assert result.facts.failed_sign_in_instance_threshold == 50
  end
end
