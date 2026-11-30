defmodule Rankscore.ConfigTest do
  @moduledoc """
  The RankScore overlay's settings. Like `Example.FieldTypes.MoneyTest`, this
  needs no activation: the modules compile in a core build. What needs the
  overlay's tables is in `projects/rankscore/test/`.
  """
  use ExUnit.Case, async: true

  alias Rankscore.Config

  @env %{
    "RANKSCORE_API_KEY" => "rs_test_key",
    "RANKSCORE_SITE" => "default",
    "RANKSCORE_ACTOR_ID" => "6f0c6f0e-58f4-4c55-9d5c-0d3f3f1f9b11"
  }

  test "is off without a key, whatever else is set" do
    assert Config.load(Map.delete(@env, "RANKSCORE_API_KEY")) == :disabled
    assert Config.load(%{@env | "RANKSCORE_API_KEY" => "  "}) == :disabled
  end

  test "defaults to drafts, new articles only, every 15 minutes" do
    assert {:ok, config} = Config.load(@env)
    refute config.publish?
    refute config.import_existing?
    assert config.poll_minutes == 15
    assert config.api_base == "https://dashboard.rankscore.co/api/integrations/v1"
  end

  test "never falls back to a default site or account" do
    for name <- ["RANKSCORE_SITE", "RANKSCORE_ACTOR_ID"] do
      assert {:error, message} = Config.load(Map.delete(@env, name))
      assert message =~ name
    end

    assert {:error, _} = Config.load(%{@env | "RANKSCORE_ACTOR_ID" => "me@example.com"})
  end

  test "publishes only when clearly told to" do
    for {value, expected} <- [{"true", true}, {"ON", true}, {"false", false}, {"ture", false}] do
      assert {:ok, %{publish?: ^expected}} =
               Config.load(Map.put(@env, "RANKSCORE_PUBLISH", value))
    end
  end

  test "the API base must be a plain https URL" do
    for base <- ["http://rankscore.test", "https://", "https://u:p@rankscore.test", "nope"] do
      assert {:error, message} = Config.load(Map.put(@env, "RANKSCORE_API_BASE", base))
      assert message =~ "RANKSCORE_API_BASE"
    end

    assert {:ok, %{api_base: "https://rankscore.test/v1"}} =
             Config.load(Map.put(@env, "RANKSCORE_API_BASE", "https://rankscore.test/v1/"))
  end

  test "refuses a polling interval under 5 minutes, or not a whole number" do
    for minutes <- ["4", "-1", "10m", "1.5"] do
      assert {:error, _} = Config.load(Map.put(@env, "RANKSCORE_POLL_MINUTES", minutes))
    end
  end

  test "inspecting the settings doesn't show the key" do
    {:ok, config} = Config.load(@env)
    refute inspect(config) =~ "rs_test_key"
  end
end
