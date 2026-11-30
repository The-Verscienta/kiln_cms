defmodule Rankscore.StagingScrubTest do
  use ExUnit.Case, async: true

  test "every table is declared for the staging scrub" do
    assert :ok = KilnCMS.Staging.PluginScrub.assert_covered!(Rankscore.Plugin)
  end
end
