defmodule KilnCMS.Challenge.ApiSignInSettingTest do
  @moduledoc """
  `api_sign_in` while its default is due to change: what the operator set
  (`KilnCMS.Challenge.api_sign_in_setting/0`), that leaving it unset still
  leaves `POST /api/auth/sign_in` unchallenged, and the one warning at boot
  for a deployment that has not chosen.

  `async: false`: the challenge configuration and `:config_warnings` are
  application env, node-wide.
  """
  use ExUnit.Case, async: false

  alias KilnCMS.Challenge
  alias KilnCMS.ChallengeFixtures

  @moduletag :capture_log

  defp config_warnings!(warnings) do
    original = Application.get_env(:kiln_cms, :config_warnings)
    Application.put_env(:kiln_cms, :config_warnings, warnings)

    on_exit(fn ->
      if original,
        do: Application.put_env(:kiln_cms, :config_warnings, original),
        else: Application.delete_env(:kiln_cms, :config_warnings)
    end)
  end

  describe "api_sign_in_setting/0" do
    test "true and false as set, :unset when nothing set it" do
      for {set, seen} <- [{true, true}, {false, false}, {:unset, :unset}] do
        ChallengeFixtures.enable!(api_sign_in: set)
        assert Challenge.api_sign_in_setting() == seen
      end
    end

    test ":unrecognized for a value the runtime config could not read, or not a boolean" do
      ChallengeFixtures.enable!(api_sign_in: :unset)
      config_warnings!([{"CHALLENGE_API_SIGN_IN", "sometimes", :boolean}])
      assert Challenge.api_sign_in_setting() == :unrecognized

      config_warnings!([{"CHALLENGE_FORMS", "sometimes", :boolean}])
      assert Challenge.api_sign_in_setting() == :unset

      ChallengeFixtures.enable!(api_sign_in: "true")
      assert Challenge.api_sign_in_setting() == :unrecognized
    end
  end

  describe "the default" do
    test "is still off: unset, unreadable or false leave the API sign-in unchallenged" do
      for set <- [:unset, false, "true"] do
        ChallengeFixtures.enable!(api_sign_in: set)
        refute Challenge.config().api_sign_in
      end

      ChallengeFixtures.enable!(api_sign_in: true)
      assert Challenge.config().api_sign_in
    end
  end

  describe "api_sign_in_boot_warning/0" do
    test "asks a deployment with a usable provider that has not chosen to choose" do
      ChallengeFixtures.enable!(api_sign_in: :unset)

      message = Challenge.api_sign_in_boot_warning()
      assert message =~ "CHALLENGE_API_SIGN_IN is not set"
      assert message =~ "A later release will ask it by default"
      assert message =~ "CHALLENGE_API_SIGN_IN=true"
      assert message =~ "CHALLENGE_API_SIGN_IN=false to keep today's behaviour"
    end

    test "says an unreadable value was not taken" do
      ChallengeFixtures.enable!(api_sign_in: :unset)
      config_warnings!([{"CHALLENGE_API_SIGN_IN", "sometimes", :boolean}])

      assert Challenge.api_sign_in_boot_warning() =~ "has a value that could not be read"
    end

    test "is quiet once the operator chose, with no provider, or with sign-in challenges off" do
      for set <- [true, false] do
        ChallengeFixtures.enable!(api_sign_in: set)
        assert Challenge.api_sign_in_boot_warning() == nil
      end

      ChallengeFixtures.enable!(api_sign_in: :unset, sign_in: :off)
      assert Challenge.api_sign_in_boot_warning() == nil

      ChallengeFixtures.enable!(api_sign_in: :unset, disabled: true)
      assert Challenge.api_sign_in_boot_warning() == nil
    end

    test "with no provider configured there is nothing to say" do
      assert Challenge.config().provider == nil
      assert Challenge.api_sign_in_boot_warning() == nil
    end
  end
end
