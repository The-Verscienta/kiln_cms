defmodule KilnCMS.Federation.ActivityTest do
  @moduledoc """
  Activity ids (#3401). An `Update` id is built from the edit's time, so the
  one case the record cannot supply must still produce a usable id.
  """
  use ExUnit.Case, async: true

  alias KilnCMS.Federation.Activity

  @identity %{
    origin: "https://kiln.example",
    actor_id: "https://kiln.example/actor",
    followers: "https://kiln.example/actor/followers"
  }

  defp document(attrs) do
    Map.merge(
      %{id: Ash.UUID.generate(), type: "post", title: "Title", url: "https://kiln.example/p"},
      attrs
    )
  end

  test "an Update's id carries the document's updated_at to the microsecond" do
    updated_at = ~U[2026-12-08 10:00:00.123456Z]
    document = document(%{updated_at: updated_at})

    assert Activity.update(document, @identity)["id"] ==
             "https://kiln.example/ap/activity/update/#{document.id}/" <>
               "#{DateTime.to_unix(updated_at, :microsecond)}"
  end

  test "an Update with no updated_at gets a unique, non-empty suffix" do
    document = document(%{updated_at: nil})
    prefix = "https://kiln.example/ap/activity/update/#{document.id}/"

    first = Activity.update(document, @identity)["id"]
    second = Activity.update(Map.delete(document, :updated_at), @identity)["id"]

    for id <- [first, second] do
      assert String.starts_with?(id, prefix)
      refute String.replace_prefix(id, prefix, "") == ""
    end

    refute first == second
  end

  test "Create and Delete ids stay one per document and verb" do
    document = document(%{updated_at: ~U[2026-12-08 10:00:00Z]})

    assert Activity.create(document, @identity)["id"] ==
             Activity.activity_id(@identity.origin, document.id, "Create")

    assert Activity.delete(document, @identity)["id"] ==
             Activity.activity_id(@identity.origin, document.id, "Delete")
  end
end
