defmodule KilnCMS.Federation.ActivityTest do
  @moduledoc """
  Activity ids (#3401, #3677). An `Update` id is built from the edit's time,
  and a `Create`'s or `Delete`'s from the publish's, so the one case the record
  cannot supply must still produce a usable id.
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

  # #3677: publish → unpublish → publish used to send one `Create` id twice
  # (and one `Delete` id twice on a second unpublish), and a receiver that
  # deduplicates on activity id dropped the second of each.
  test "a Create's id carries the publish's published_at, so a re-publish gets a new one" do
    first_publish = ~U[2026-12-08 10:00:00.123456Z]
    second_publish = ~U[2026-12-09 08:30:00.000001Z]
    document = document(%{published_at: first_publish, updated_at: first_publish})

    first = Activity.create(document, @identity)["id"]

    assert first ==
             "https://kiln.example/ap/activity/create/#{document.id}/" <>
               "#{DateTime.to_unix(first_publish, :microsecond)}"

    refute Activity.create(%{document | published_at: second_publish}, @identity)["id"] == first
  end

  # The outbox rebuilds the `Create` on every request, so its id must not move
  # with an edit, or the outbox and the delivered activity disagree.
  test "a Create's id does not change with an edit" do
    document =
      document(%{published_at: ~U[2026-12-08 10:00:00Z], updated_at: ~U[2026-12-08 10:00:00Z]})

    edited = %{document | updated_at: ~U[2026-12-08 11:00:00Z]}

    assert Activity.create(edited, @identity)["id"] == Activity.create(document, @identity)["id"]
  end

  test "a Delete is paired with the publish it withdraws" do
    first_publish = ~U[2026-12-08 10:00:00.123456Z]
    document = document(%{published_at: first_publish})

    first = Activity.delete(document, @identity)["id"]

    assert first ==
             "https://kiln.example/ap/activity/delete/#{document.id}/" <>
               "#{DateTime.to_unix(first_publish, :microsecond)}"

    assert first == Activity.activity_id(@identity.origin, document.id, "Delete", first_publish)

    second =
      Activity.delete(%{document | published_at: ~U[2026-12-09 08:30:00Z]}, @identity)["id"]

    refute second == first
  end

  test "a Delete with no published_at gets a unique, non-empty suffix" do
    document = %{id: Ash.UUID.generate()}
    prefix = "https://kiln.example/ap/activity/delete/#{document.id}/"

    first = Activity.delete(document, @identity)["id"]
    second = Activity.delete(Map.put(document, :published_at, nil), @identity)["id"]

    for id <- [first, second] do
      assert String.starts_with?(id, prefix)
      refute String.replace_prefix(id, prefix, "") == ""
    end

    refute first == second
  end

  describe "the object id (#3712)" do
    test "is the bare id without a suffix, and suffixed with one" do
      id = Ash.UUID.generate()

      assert Activity.object_id("https://kiln.example", id) ==
               "https://kiln.example/ap/object/#{id}"

      assert Activity.object_id("https://kiln.example", id, nil) ==
               "https://kiln.example/ap/object/#{id}"

      assert Activity.object_id("https://kiln.example", id, 42) ==
               "https://kiln.example/ap/object/#{id}/42"
    end

    test "Create, Update and Delete all name the document's current object" do
      document =
        document(%{object_suffix: 1_700_000_000_000_000, published_at: ~U[2026-12-08 10:00:00Z]})

      expected = "https://kiln.example/ap/object/#{document.id}/1700000000000000"

      assert Activity.create(document, @identity)["object"]["id"] == expected
      assert Activity.update(document, @identity)["object"]["id"] == expected
      assert Activity.delete(document, @identity)["object"]["id"] == expected
    end

    test "a document with no suffix keeps the bare id everywhere" do
      document = document(%{published_at: ~U[2026-12-08 10:00:00Z]})
      expected = "https://kiln.example/ap/object/#{document.id}"

      for activity <- [Activity.create(document, @identity), Activity.update(document, @identity)] do
        assert activity["object"]["id"] == expected
      end

      assert Activity.delete(document, @identity)["object"]["id"] == expected
    end
  end
end
