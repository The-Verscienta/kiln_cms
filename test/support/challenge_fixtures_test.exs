defmodule KilnCMS.ChallengeFixturesTest do
  @moduledoc """
  `KilnCMS.ChallengeFixtures.pin_windows!/1`'s `:alert` and `{:rate_limit, _}`
  axes (#3611): each pins the window it names, keeps every budget, and puts
  the configuration back on exit.

  `async: false`: the pins are `Application.put_env/3`, node-wide.
  """
  use KilnCMS.DataCase, async: false

  alias KilnCMS.Accounts.AccountThrottle
  alias KilnCMS.ChallengeFixtures
  alias KilnCMSWeb.RateLimit

  defp throttle_env, do: Application.get_env(:kiln_cms, AccountThrottle, [])
  defp rate_limit_env, do: Application.get_env(:kiln_cms, RateLimit, [])

  # Every test below pins, and the restore is an `on_exit/1` callback, so it
  # can only be seen from the test after: each one starts by checking it finds
  # the configuration the module started with, whatever order they run in.
  setup_all do
    %{throttle: throttle_env(), rate_limit: rate_limit_env()}
  end

  setup %{throttle: throttle, rate_limit: rate_limit} do
    assert throttle_env() == throttle
    assert rate_limit_env() == rate_limit
    :ok
  end

  test "an :alert pin makes a claimed alert window stay spent" do
    before = throttle_env()
    ChallengeFixtures.pin_windows!([:alert])

    pinned = Keyword.fetch!(throttle_env(), :alert_window)
    assert pinned > AccountThrottle.defaults()[:alert_window]
    assert Keyword.delete(throttle_env(), :alert_window) == Keyword.delete(before, :alert_window)

    address = "pin-alert-#{System.unique_integer([:positive])}@example.com"
    on_exit(fn -> AccountThrottle.reset(address) end)

    assert AccountThrottle.alert_allowed?(address)
    refute AccountThrottle.alert_allowed?(address)
  end

  test "a {:rate_limit, bucket} pin swaps the window and keeps the limit" do
    {limit, scale} = Map.fetch!(RateLimit.limits(), :unlock)
    {register_limit, _} = Map.fetch!(RateLimit.limits(), :register)
    others = Map.drop(RateLimit.limits(), [:unlock, :register])

    ChallengeFixtures.pin_windows!([{:rate_limit, :unlock}, {:rate_limit, :register}])

    assert {^limit, pinned} = Map.fetch!(RateLimit.limits(), :unlock)
    assert pinned != scale
    assert {^register_limit, ^pinned} = Map.fetch!(RateLimit.limits(), :register)
    assert Map.drop(RateLimit.limits(), [:unlock, :register]) == others
  end

  test "pins only the shared rate-limit buckets" do
    assert_raise ArgumentError, ~r/shared rate-limit buckets/, fn ->
      ChallengeFixtures.pin_windows!([{:rate_limit, :api}])
    end
  end
end
