defmodule KilnCMS.CMS.FieldSchemaRefireTest do
  @moduledoc """
  Deleting or retyping a custom field re-fires its type (#3416), flagged or
  not: an already-fired artifact otherwise kept serving the deleted key, or
  the value under its old type, until each document happened to fire again.
  `SyncFieldValues` purges the stored key in SQL, but it never touches the
  artifacts.

  A retype leaves the stored value as it was (nothing coerces "five" into an
  integer), so the retype case here is one whose new type the fire itself
  changes: a plain field turned `:computed`.
  """
  use KilnCMSWeb.ConnCase, async: true

  use Oban.Testing, repo: KilnCMS.Repo

  alias KilnCMS.CMS

  defp uniq, do: System.unique_integer([:positive])

  defp field!(admin, type, attrs) do
    CMS.create_field_definition!(
      Map.merge(%{type_definition_id: type.id, label: "Field", field_type: :string}, attrs),
      actor: admin
    )
  end

  defp entry!(admin, type, custom_fields) do
    %{
      title: "Doc #{uniq()}",
      slug: "refire-#{uniq()}",
      type_definition_id: type.id,
      custom_fields: custom_fields
    }
    |> CMS.create_entry!(actor: admin)
    |> CMS.publish_entry!(actor: admin)
  end

  defp served(type, entry) do
    build_conn()
    |> get("/api/content/#{type.name}/#{entry.slug}")
    |> json_response(200)
    |> Map.fetch!("custom_fields")
  end

  setup do
    admin =
      Ash.Seed.seed!(KilnCMS.Accounts.User, %{
        email: "refire-#{uniq()}@example.com",
        hashed_password: Bcrypt.hash_pwd_salt("password123456"),
        confirmed_at: DateTime.utc_now(),
        role: :admin
      })

    type =
      CMS.create_type_definition!(%{name: "refire#{uniq()}", label: "Refire"}, actor: admin)

    %{admin: admin, type: type}
  end

  test "deleting and retyping an unflagged field drops the old values from the artifact",
       %{admin: admin, type: type} do
    gone = field!(admin, type, %{name: "gone", label: "Gone"})
    count = field!(admin, type, %{name: "count", label: "Count"})
    field!(admin, type, %{name: "kept", label: "Kept"})

    entry = entry!(admin, type, %{"gone" => "stale-gone", "count" => "five", "kept" => "here"})
    KilnCMS.DataCase.drain_oban()

    assert %{"gone" => "stale-gone", "count" => "five", "kept" => "here"} = served(type, entry)

    CMS.destroy_field_definition!(gone, actor: admin)

    # The formula replaces the stored value, so its loss has to be agreed to.
    CMS.update_field_definition!(
      count,
      %{field_type: :computed, compute: "[{{ kept }}]", remove_at_most: 1},
      actor: admin
    )

    KilnCMS.DataCase.drain_oban()

    fields = served(type, entry)
    refute Map.has_key?(fields, "gone")
    assert fields["count"] == "[here]"
    assert fields["kept"] == "here"
  end

  test "a new type is served, converted, without the entry being saved again",
       %{admin: admin, type: type} do
    count = field!(admin, type, %{name: "count", label: "Count"})
    entry = entry!(admin, type, %{"count" => "5"})
    KilnCMS.DataCase.drain_oban()
    assert served(type, entry)["count"] == "5"

    CMS.update_field_definition!(count, %{field_type: :integer}, actor: admin)
    KilnCMS.DataCase.drain_oban()
    assert served(type, entry)["count"] === 5
  end

  test "deleting an unflagged group sub-field drops its value from the artifact",
       %{admin: admin, type: type} do
    group = field!(admin, type, %{name: "spec", label: "Spec", field_type: :group})

    sub =
      CMS.create_field_definition!(
        %{group_of_id: group.id, name: "colour", label: "Colour", field_type: :string},
        actor: admin
      )

    CMS.create_field_definition!(
      %{group_of_id: group.id, name: "size", label: "Size", field_type: :string},
      actor: admin
    )

    entry = entry!(admin, type, %{"spec" => %{"colour" => "stale-red", "size" => "L"}})
    KilnCMS.DataCase.drain_oban()
    assert served(type, entry)["spec"]["colour"] == "stale-red"

    CMS.destroy_field_definition!(sub, actor: admin)
    KilnCMS.DataCase.drain_oban()

    spec = served(type, entry)["spec"]
    refute inspect(spec) =~ "stale-red"
    assert spec["size"] == "L"
  end

  test "the re-fire is queued after the stored values are synced" do
    # Both register `after_transaction` hooks, run in declaration order: a
    # sweep queued before the sync's purge commits could fire a row that
    # still holds the removed value, with nothing to fire it again.
    modules =
      KilnCMS.CMS.FieldDefinition
      |> Ash.Resource.Info.changes()
      |> Enum.map(fn %{change: {module, _opts}} -> module end)

    sync = Enum.find_index(modules, &(&1 == KilnCMS.CMS.Changes.SyncFieldValues))
    bust = Enum.find_index(modules, &(&1 == KilnCMS.CMS.Changes.BustTypeRegistry))
    assert sync && bust && sync < bust
  end

  test "deleting several fields of a type queues each document once",
       %{admin: admin, type: type} do
    one = field!(admin, type, %{name: "one", label: "One"})
    two = field!(admin, type, %{name: "two", label: "Two"})
    entry = entry!(admin, type, %{"one" => "a", "two" => "b"})
    KilnCMS.DataCase.drain_oban()

    CMS.destroy_field_definition!(one, actor: admin)
    CMS.destroy_field_definition!(two, actor: admin)

    assert [_one] = all_enqueued(worker: KilnCMS.Firing.FireWorker, args: %{"id" => entry.id})
  end
end
